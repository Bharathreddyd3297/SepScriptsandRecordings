#!/bin/bash
server="Production-Server"
echo "============================="
echo "Server health monitoring"
echo "Server Name: $server"
echo "============================="

for check in disk memory
do
    echo "checking $check"
    if [ "$check" = "disk" ]
    then
        df -h /
    else
        free -h
    fi

    echo "============================="
done
count=1
while [ $count -le 5 ]
do
    echo "health check number : $count"
    date
    count=$((count+1))
done

disk=$(df -h / | awk 'NR==2 {print $5}' | tr -d '%')
if [ $disk -gt 80 ]
then
    echo "warning: disk usage is high"
else
    echo "server is healthy"
fi

echo "Monitoring completed"