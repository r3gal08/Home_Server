#!/bin/bash

# Pull and install package
curl https://rclone.org/install.sh | sudo bash

# Configure rclone binary
/home/admin/.config/rclone/rclone.conf

# Show location of config file
rclone config file
