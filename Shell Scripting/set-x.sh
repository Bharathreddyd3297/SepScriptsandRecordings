#!/bin/bash
set -x
echo "========= process report=========="
ps -ef
echo "=========Searching for Azure process ==========="
ps -ef | grep "azure"
echo "=========script completed==========="