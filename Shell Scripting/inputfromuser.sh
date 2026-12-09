#!/bin/bash
echo "---interactive user input----"
read -p "enter your username:" user_name
read -sp "enter your password:" user_pass
echo ""
read -p "enter environment [default: staging]:" env_name
env_name="${env_name:-staging}"
echo ""
echo "summary of the interactive input"
echo "username: $user_name"
echo "Environment: $env_name"
echo "======================="
