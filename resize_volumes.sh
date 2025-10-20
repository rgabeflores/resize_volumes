#!/bin/bash

# Script to resize EBS volumes for EC2 instances
# Usage: ./resize_volumes.sh <csv_file> [aws_profile] [region]

set -euo pipefail

# Configuration
CSV_FILE="${1:-./in/instances.csv}"
PROFILE="${2:-}"  # AWS CLI profile (optional)
NEW_SIZE=100  # New size in GiB
REGION="${3:-us-west-2}"
MAX_WAIT_TIME=600  # Maximum wait time in seconds (10 minutes)

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Get AWS CLI profile argument
get_profile_arg() {
    if [ -n "$PROFILE" ]; then
        echo "--profile $PROFILE"
    fi
}

# Check if AWS CLI is installed
check_aws_cli() {
    if ! command -v aws &> /dev/null; then
        log_error "AWS CLI is not installed. Please install it first."
        exit 1
    fi
}

# Check if CSV file exists
check_csv_file() {
    if [ ! -f "$CSV_FILE" ]; then
        log_error "CSV file not found: $CSV_FILE"
        log_info "Usage: $0 <csv_file> [aws_profile]"
        exit 1
    fi
}

# Read instances from CSV file
read_instances_from_csv() {
    local csv_file=$1
    
    # Skip header line and read the CSV
    tail -n +2 "$csv_file" | while IFS=',' read -r instance_id instance_name instance_ssh; do
        # Skip empty lines
        [ -z "$instance_id" ] && continue
        
        echo "$instance_id|$instance_name|$instance_ssh"
    done
}

# Get volume ID for an instance at /dev/sdc
get_volume() {
    local instance_id=$1
    local volume_id
    
    volume_id=$(aws ec2 describe-instances \
        --instance-ids "$instance_id" \
        --region "$REGION" \
        $(get_profile_arg) \
        --query 'Reservations[0].Instances[0].BlockDeviceMappings[?DeviceName==`/dev/sdc`].Ebs.VolumeId' \
        --output text 2>/dev/null)
    
    if [ -z "$volume_id" ] || [ "$volume_id" == "None" ]; then
        log_error "Could not find volume at /dev/sdc for instance $instance_id"
        return 1
    fi
    
    echo "$volume_id"
}

# Get current volume size
get_volume_size() {
    local volume_id=$1
    local size
    
    size=$(aws ec2 describe-volumes \
        --volume-ids "$volume_id" \
        --region "$REGION" \
        $(get_profile_arg) \
        --query 'Volumes[0].Size' \
        --output text 2>/dev/null)
    
    echo "$size"
}

# Modify volume size
modify_volume() {
    local volume_id=$1
    local new_size=$2
    
    log_info "Modifying volume $volume_id to ${new_size}GiB..."
    
    aws ec2 modify-volume \
        --volume-id "$volume_id" \
        --size "$new_size" \
        --region "$REGION" \
        $(get_profile_arg) > /dev/null
    
    if [ $? -eq 0 ]; then
        log_info "Volume modification initiated successfully"
        return 0
    else
        log_error "Failed to modify volume"
        return 1
    fi
}

# Wait for volume modification to complete
wait_for_volume_modification() {
    local volume_id=$1
    local elapsed=0
    local interval=10
    
    log_info "Waiting for volume modification to complete..."
    
    while [ $elapsed -lt $MAX_WAIT_TIME ]; do
        local state
        state=$(aws ec2 describe-volumes-modifications \
            --volume-ids "$volume_id" \
            --region "$REGION" \
            $(get_profile_arg) \
            --query 'VolumesModifications[0].ModificationState' \
            --output text 2>/dev/null)
        
        if [ "$state" == "completed" ]; then
            log_info "Volume modification completed"
            return 0
        elif [ "$state" == "failed" ]; then
            log_error "Volume modification failed"
            return 1
        fi
        
        echo -n "."
        sleep $interval
        elapsed=$((elapsed + interval))
    done
    
    echo ""
    log_error "Timeout waiting for volume modification"
    return 1
}

# Extend filesystem on the instance
extend_filesystem() {
    local instance_id=$1
    local device_name=$2
    
    log_info "To extend the filesystem on instance $instance_id, run these commands via SSM or SSH:"
    echo ""
    echo "  # For ext4/xfs filesystems:"
    echo "  sudo growpart /dev/sdc 1"
    echo "  sudo resize2fs /dev/sdc1  # For ext4"
    echo "  sudo xfs_growfs /mount/point  # For xfs (replace with actual mount point)"
    echo ""
    echo "  # Or use this one-liner to detect and extend:"
    echo "  sudo growpart /dev/sdc 1 && sudo resize2fs /dev/sdc1 || sudo xfs_growfs /mount/point"
    echo ""
}

# Process a single instance
process_instance() {
    local instance_id=$1
    local instance_name=${2:-"Unknown"}
    
    log_info "Processing instance: $instance_id"
    log_info "Instance name: $instance_name"
    
    # Get volume at /dev/sdc
    local volume_id
    volume_id=$(get_volume "$instance_id")
    if [ $? -ne 0 ]; then
        return 1
    fi
    
    log_info "Found volume at /dev/sdc: $volume_id"
    
    # Get current size
    local current_size
    current_size=$(get_volume_size "$volume_id")
    log_info "Current size: ${current_size}GiB"
    
    # Check if resize is needed
    if [ "$current_size" -ge "$NEW_SIZE" ]; then
        log_warn "Volume is already ${current_size}GiB (>= ${NEW_SIZE}GiB). Skipping."
        return 0
    fi
    
    # Modify volume
    if ! modify_volume "$volume_id" "$NEW_SIZE"; then
        return 1
    fi
    
    # Wait for modification
    #if ! wait_for_volume_modification "$volume_id"; then
    #    return 1
    #fi
    
    # Show filesystem extension instructions
    extend_filesystem "$instance_id" "/dev/sdc1"
    
    log_info "Successfully resized volume for instance $instance_id"
    echo "----------------------------------------"
    
    return 0
}

# Main execution
main() {
    log_info "Starting EBS volume resize process"
    log_info "CSV file: $CSV_FILE"
    log_info "Region: $REGION"
    if [ -n "$PROFILE" ]; then
        log_info "Profile: $PROFILE"
    else
        log_info "Profile: default"
    fi
    log_info "Target size: ${NEW_SIZE}GiB"
    echo "----------------------------------------"
    
    check_aws_cli
    check_csv_file
    
    local success_count=0
    local failure_count=0
    local total_count=0
    
    # Read instances from CSV
    while IFS='|' read -r instance_id instance_name instance_ssh; do
        ((total_count++))
        
        if process_instance "$instance_id" "$instance_name"; then
            ((success_count++))
        else
            ((failure_count++))
            log_error "Failed to process instance $instance_id"
        fi
    done < <(read_instances_from_csv "$CSV_FILE")
    
    echo "========================================"
    log_info "Summary:"
    log_info "  Total instances: $total_count"
    log_info "  Successful: $success_count"
    [ $failure_count -gt 0 ] && log_error "  Failed: $failure_count" || log_info "  Failed: $failure_count"
    echo "========================================"
    
    # Exit with error if any failures
    [ $failure_count -gt 0 ] && exit 1 || exit 0
}

# Run main function
main
