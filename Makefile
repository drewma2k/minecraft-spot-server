STACK ?= MinecraftSpotStack

.PHONY: roll ssh console interrupt logs logs-server cost

roll:
	@id=$$(aws ec2 describe-instances \
	  --filters "Name=tag:aws:cloudformation:stack-name,Values=$(STACK)" \
	            "Name=instance-state-name,Values=running" \
	  --query 'Reservations[].Instances[0].InstanceId' --output text); \
	if [ -n "$$id" ] && [ "$$id" != "None" ]; then \
	  echo "Running pre-roll (60s warning + backup) on $$id"; \
	  cmd=$$(aws ssm send-command --instance-ids "$$id" \
	    --document-name AWS-RunShellScript \
	    --parameters 'commands=["/opt/minecraft/bin/pre-roll.sh"]' \
	    --timeout-seconds 600 \
	    --query 'Command.CommandId' --output text); \
	  while :; do \
	    st=$$(aws ssm get-command-invocation --command-id "$$cmd" --instance-id "$$id" \
	          --query 'Status' --output text 2>/dev/null || echo Pending); \
	    case "$$st" in \
	      Pending|InProgress|Delayed) sleep 10 ;; \
	      Success) break ;; \
	      *) echo "pre-roll $$st; aborting" >&2; \
	         aws ssm get-command-invocation --command-id "$$cmd" --instance-id "$$id" \
	           --query 'StandardErrorContent' --output text >&2; exit 1 ;; \
	    esac; \
	  done; \
	  echo "Pre-roll complete"; \
	else \
	  echo "No running instance; skipping pre-roll"; \
	fi; \
	asg=$$(aws cloudformation describe-stack-resources --stack-name $(STACK) \
	  --query "StackResources[?ResourceType=='AWS::AutoScaling::AutoScalingGroup'].PhysicalResourceId" \
	  --output text); \
	echo "Starting instance refresh on $$asg"; \
	aws autoscaling start-instance-refresh --auto-scaling-group-name "$$asg" \
	  --preferences '{"MinHealthyPercentage":0,"InstanceWarmup":300}'

ssh:
	@id=$$(aws ec2 describe-instances \
	  --filters "Name=tag:aws:cloudformation:stack-name,Values=$(STACK)" \
	            "Name=instance-state-name,Values=running" \
	  --query 'Reservations[].Instances[0].InstanceId' --output text); \
	test -n "$$id" || { echo "no running instance found for stack $(STACK)" >&2; exit 1; }; \
	echo "Starting SSM session on $$id"; \
	aws ssm start-session --target "$$id"

# Simulate a spot interruption notice via FIS. The template targets a single
# spot instance by ARN, which goes stale every time the ASG rolls — so we
# repoint the target at the current running instance before starting.
# Override the template with FIS_TEMPLATE_ID=...
FIS_TEMPLATE_ID ?= EXTB5WZ5egMTjmHsn
REGION ?= us-east-1
interrupt:
	@id=$$(aws ec2 describe-instances \
	  --filters "Name=tag:aws:cloudformation:stack-name,Values=$(STACK)" \
	            "Name=instance-state-name,Values=running" \
	  --query 'Reservations[].Instances[0].InstanceId' --output text); \
	test -n "$$id" -a "$$id" != "None" || { echo "no running instance for $(STACK)" >&2; exit 1; }; \
	acct=$$(aws sts get-caller-identity --query Account --output text); \
	arn="arn:aws:ec2:$(REGION):$$acct:instance/$$id"; \
	echo "Pointing $(FIS_TEMPLATE_ID) at $$arn"; \
	aws fis update-experiment-template --id $(FIS_TEMPLATE_ID) \
	  --targets "SpotInstances-Target-1={resourceType=aws:ec2:spot-instance,resourceArns=$$arn,selectionMode=ALL}" \
	  >/dev/null; \
	echo "Starting FIS experiment"; \
	aws fis start-experiment --experiment-template-id $(FIS_TEMPLATE_ID) \
	  --query 'experiment.{id:id,state:state.status}' --output table

# Tail the watcher/backup syslog log group across all instances.
logs:
	@echo "Tailing /minecraft/syslog (Ctrl-C to stop)"; \
	aws logs tail /minecraft/syslog --follow --since 10m

# Tail the Minecraft server console log group across all instances.
logs-server:
	@echo "Tailing /minecraft/server (Ctrl-C to stop)"; \
	aws logs tail /minecraft/server --follow --since 10m

# This calendar month's AWS spend (EC2/EBS/S3/EIP) via Cost Explorer,
# filtered on the project=minecraft-spot-server tag.
cost:
	@scripts/monthly-cost.sh

console:
	@id=$$(aws ec2 describe-instances \
	  --filters "Name=tag:aws:cloudformation:stack-name,Values=$(STACK)" \
	            "Name=instance-state-name,Values=running" \
	  --query 'Reservations[].Instances[0].InstanceId' --output text); \
	test -n "$$id" || { echo "no running instance found for stack $(STACK)" >&2; exit 1; }; \
	aws ssm start-session --target "$$id" \
	  --document-name AWS-StartInteractiveCommand \
	  --parameters 'command=["sudo mc-console"]'
