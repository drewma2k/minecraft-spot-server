from pathlib import Path
from typing import Optional, Sequence

import aws_cdk as cdk
from aws_cdk import (
    aws_autoscaling as autoscaling,
    aws_ec2 as ec2,
    aws_events as events,
    aws_events_targets as targets,
    aws_iam as iam,
    aws_s3 as s3,
    aws_s3_assets as s3_assets,
    aws_ssm as ssm,
)
from constructs import Construct


SERVER_DIR = Path(__file__).parent / "server"


class MinecraftSpotStack(cdk.Stack):
    def __init__(
        self,
        scope: Construct,
        construct_id: str,
        *,
        instance_types: Sequence[str],
        purpur_minecraft_version: str,
        ssh_cidr: Optional[str] = None,
        **kwargs,
    ) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # ---- Cost-attribution tag on everything ----
        # A stack-level tag cascades to every taggable resource in the stack,
        # including the ASG (which propagates it to launched instances and
        # their volumes). This is the single tag scripts/monthly-cost.sh
        # filters Cost Explorer on, so the value is unique to this server.
        cdk.Tags.of(self).add("project", "minecraft-spot-server")

        # ---- Networking: public-only VPC (no NAT cost) ----
        vpc = ec2.Vpc(
            self,
            "Vpc",
            max_azs=3,
            nat_gateways=0,
            subnet_configuration=[
                ec2.SubnetConfiguration(
                    name="public", subnet_type=ec2.SubnetType.PUBLIC, cidr_mask=24
                ),
            ],
        )

        # ---- World backup bucket ----
        world_bucket = s3.Bucket(
            self,
            "WorldBucket",
            versioned=True,
            block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
            encryption=s3.BucketEncryption.S3_MANAGED,
            lifecycle_rules=[
                s3.LifecycleRule(
                    noncurrent_version_expiration=cdk.Duration.days(30),
                    abort_incomplete_multipart_upload_after=cdk.Duration.days(1),
                ),
            ],
            removal_policy=cdk.RemovalPolicy.RETAIN,
        )

        # ---- Elastic IP (stable address across spot replacements) ----
        eip = ec2.CfnEIP(self, "ServerEip", domain="vpc")

        # ---- Persistent EBS volume holding the entire server dir ----
        # AZ-bound, so the ASG is constrained to a single subnet. Survives
        # instance termination (RETAIN). The world, plugin data, server
        # configs, and jar all live here once the volume has been mkfs'd.
        primary_subnet = vpc.public_subnets[0]
        primary_az = primary_subnet.availability_zone
        world_volume = ec2.CfnVolume(
            self,
            "WorldVolume",
            availability_zone=primary_az,
            size=30,
            volume_type="gp3",
            encrypted=True,
        )
        world_volume.apply_removal_policy(cdk.RemovalPolicy.RETAIN)

        # ---- Security group ----
        sg = ec2.SecurityGroup(
            self, "ServerSg", vpc=vpc, description="Minecraft server SG", allow_all_outbound=True
        )
        sg.add_ingress_rule(ec2.Peer.any_ipv4(), ec2.Port.tcp(25565), "Minecraft TCP")
        if ssh_cidr:
            sg.add_ingress_rule(ec2.Peer.ipv4(ssh_cidr), ec2.Port.tcp(22), "SSH")

        # ---- IAM role ----
        role = iam.Role(
            self,
            "InstanceRole",
            assumed_by=iam.ServicePrincipal("ec2.amazonaws.com"),
            managed_policies=[
                iam.ManagedPolicy.from_aws_managed_policy_name("AmazonSSMManagedInstanceCore"),
                iam.ManagedPolicy.from_aws_managed_policy_name("CloudWatchAgentServerPolicy"),
            ],
        )
        world_bucket.grant_read_write(role)
        role.add_to_policy(
            iam.PolicyStatement(
                actions=[
                    "ec2:AssociateAddress",
                    "ec2:DescribeAddresses",
                    "ec2:AttachVolume",
                    "ec2:DescribeVolumes",
                ],
                resources=["*"],
            )
        )

        # RCON password generated once and stored in SSM Parameter Store.
        # The instance fetches it via SDK at boot — never baked into userdata.
        rcon_password_param = ssm.StringParameter(
            self,
            "RconPassword",
            parameter_name="/minecraft/rcon-password",
            string_value=cdk.Names.unique_id(self)[-24:] + "-rcon",
            tier=ssm.ParameterTier.STANDARD,
        )
        rcon_password_param.grant_read(role)

        # ---- Server bundle (jar + configs, shipped from this repo) ----
        # Everything under server/files/ — including the Purpur jar — is
        # zipped and uploaded to the CDK asset bucket; the instance fetches
        # it on every boot. Editing a config and redeploying actually
        # changes the server.
        jar_path = SERVER_DIR / "files" / "purpur.jar"
        if not jar_path.exists():
            raise FileNotFoundError(
                f"{jar_path} not found. Run scripts/sync-purpur.sh "
                f"to download the Purpur server jar before deploying."
            )
        server_files = s3_assets.Asset(
            self, "ServerFiles", path=str(SERVER_DIR / "files")
        )
        server_files.grant_read(role)

        # ---- Userdata ----
        # Scripts and systemd units are NOT embedded here — they live on the
        # persistent EBS volume under /opt/minecraft/server/.bin and
        # /opt/minecraft/server/.systemd. Userdata installs them from there
        # at boot. This keeps userdata under EC2's 16 KB limit.
        def read(rel: str) -> str:
            return (SERVER_DIR / rel).read_text()

        substitutions = dict(
            BUCKET=world_bucket.bucket_name,
            EIP_ALLOC_ID=eip.attr_allocation_id,
            MC_VERSION=purpur_minecraft_version,
            RCON_PASSWORD_PARAM=rcon_password_param.parameter_name,
            REGION=self.region,
            SERVER_FILES_S3_URL=server_files.s3_object_url,
            WORLD_VOLUME_ID=world_volume.ref,
        )

        # Plain @@KEY@@ substitution — shell uses $ heavily, so we avoid
        # string.Template's $-based syntax.
        userdata_text = read("userdata.sh")
        for key, value in substitutions.items():
            marker = f"@@{key}@@"
            if marker not in userdata_text:
                raise ValueError(f"userdata.sh missing marker {marker}")
            userdata_text = userdata_text.replace(marker, value)
        user_data = ec2.UserData.for_linux()
        user_data.add_commands(userdata_text)

        # ---- Launch template + ASG (mixed spot instance types) ----
        lt = ec2.LaunchTemplate(
            self,
            "LaunchTemplate",
            machine_image=ec2.MachineImage.latest_amazon_linux2023(),
            role=role,
            security_group=sg,
            user_data=user_data,
            require_imdsv2=True,
            block_devices=[
                ec2.BlockDevice(
                    device_name="/dev/xvda",
                    volume=ec2.BlockDeviceVolume.ebs(
                        20,
                        volume_type=ec2.EbsDeviceVolumeType.GP3,
                        delete_on_termination=True,
                        encrypted=True,
                    ),
                ),
            ],
        )

        asg = autoscaling.AutoScalingGroup(
            self,
            "Asg",
            vpc=vpc,
            # Pin to the volume's AZ — EBS attach is AZ-local.
            vpc_subnets=ec2.SubnetSelection(subnets=[primary_subnet]),
            mixed_instances_policy=autoscaling.MixedInstancesPolicy(
                launch_template=lt,
                launch_template_overrides=[
                    autoscaling.LaunchTemplateOverrides(instance_type=ec2.InstanceType(t))
                    for t in instance_types
                ],
                instances_distribution=autoscaling.InstancesDistribution(
                    on_demand_base_capacity=0,
                    on_demand_percentage_above_base_capacity=0,
                    spot_allocation_strategy=autoscaling.SpotAllocationStrategy.CAPACITY_OPTIMIZED,
                ),
            ),
            min_capacity=1,
            max_capacity=1,
            desired_capacity=1,
            health_check=autoscaling.HealthCheck.ec2(grace=cdk.Duration.minutes(5)),
        )
        cdk.Tags.of(asg).add("Name", "minecraft-spot")
        cdk.Tags.of(asg).add("app", "minecraft")

        # ---- Defense-in-depth: EventBridge -> SSM RunCommand backup ----
        # Primary trigger is the on-instance watcher; this catches the rare case
        # where the watcher hasn't started yet (interruption shortly after boot).
        rule = events.Rule(
            self,
            "SpotInterruptionRule",
            event_pattern=events.EventPattern(
                source=["aws.ec2"],
                detail_type=["EC2 Spot Instance Interruption Warning"],
            ),
        )
        rule.add_target(
            targets.AwsApi(
                service="SSM",
                action="sendCommand",
                parameters={
                    "DocumentName": "AWS-RunShellScript",
                    "Targets": [{"Key": "tag:app", "Values": ["minecraft"]}],
                    "Parameters": {"commands": ["/opt/minecraft/bin/backup.sh"]},
                    "TimeoutSeconds": 110,
                },
                policy_statement=iam.PolicyStatement(
                    actions=["ssm:SendCommand"], resources=["*"]
                ),
            )
        )

        # ---- Outputs ----
        cdk.CfnOutput(
            self,
            "ServerAddress",
            value=eip.ref,
            description="Connect Minecraft client to this IP (port 25565)",
        )
        cdk.CfnOutput(self, "WorldBucketName", value=world_bucket.bucket_name)
