import json
import boto3
import os
import logging
import time

logger = logging.getLogger()
logger.setLevel(logging.INFO)

s3 = boto3.client('s3')
ssm = boto3.client('ssm')
asg = boto3.client('autoscaling')

def lambda_handler(event, context):
    try:
        logger.info("Received raw event: %s", json.dumps(event))

        # Extract the inner Auto Scaling event
        if 'Records' in event and len(event['Records']) > 0:
            # SNS-wrapped message
            sns_message = json.loads(event['Records'][0]['Sns']['Message'])
            logger.info("Parsed SNS message")
        else:
            sns_message = event

        # Now extract the detail
        detail = sns_message.get('detail') or sns_message

        instance_id = detail['EC2InstanceId']
        asg_name = detail['AutoScalingGroupName']
        hook_name = detail['LifecycleHookName']
        token = detail.get('LifecycleActionToken')

        logger.info(f"Final backup triggered for instance {instance_id} in ASG {asg_name}")

        bucket_name = os.environ['BUCKET_NAME']

        # Trigger final backup via SSM
        logger.info("Sending SSM Run Command for final backup...")
        ssm.send_command(
            InstanceIds=[instance_id],
            DocumentName="AWS-RunShellScript",
            Parameters={
                'commands': [
                    'STATE_FILE="/app/state.json"',
                    f'BUCKET="{bucket_name}"',
                    'TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")',
                    'INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)',
                    'BACKUP_KEY="instances/${INSTANCE_ID}/openclaw-backup.tar.gz"',
                    '',
                    'if [ -f "$STATE_FILE" ]; then',
                    '  echo "Final backup at $(date)"',
                    '  tar -czf /tmp/backup.tar.gz -C /data openclaw 2>/dev/null || true',
                    '  aws s3 cp /tmp/backup.tar.gz "s3://$BUCKET/$BACKUP_KEY" --no-progress',
                    'else',
                    '  echo "No state file found"',
                    'fi'
                ]
            },
            TimeoutSeconds=150
        )

        time.sleep(15)

        # Complete the lifecycle action
        if token:
            asg.complete_lifecycle_action(
                LifecycleHookName=hook_name,
                AutoScalingGroupName=asg_name,
                LifecycleActionToken=token,
                LifecycleActionResult='CONTINUE'
            )

        logger.info("Lifecycle hook completed successfully")
        return {'status': 'success'}

    except Exception as e:
        logger.error(f"Error in final backup Lambda: {str(e)}")
        # Try to continue termination anyway
        try:
            if 'hook_name' in locals() and 'asg_name' in locals() and 'token' in locals():
                asg.complete_lifecycle_action(
                    LifecycleHookName=hook_name,
                    AutoScalingGroupName=asg_name,
                    LifecycleActionToken=token,
                    LifecycleActionResult='CONTINUE'
                )
        except:
            pass
        raise
