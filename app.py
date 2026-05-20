#!/usr/bin/env python3
import os
import aws_cdk as cdk

from minecraft_stack import MinecraftSpotStack

app = cdk.App()

MinecraftSpotStack(
    app,
    "MinecraftSpotStack",
    env=cdk.Environment(
        account=os.environ.get("CDK_DEFAULT_ACCOUNT"),
        region=os.environ.get("CDK_DEFAULT_REGION", "us-east-1"),
    ),
    instance_types=["t3.large"],
    purpur_minecraft_version="26.1.2",
    # Allowlist for SSH; set to a CIDR like "1.2.3.4/32" to open port 22
    ssh_cidr=None,
)

app.synth()
