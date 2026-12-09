#!/bin/bash
count=1
while [ $count -le 5 ]
do
    echo $count
    count=$((count+1))
done

===============
#!/bin/bash
number=14
count=1
while [ $count -le 10 ]
do
    echo "$number x $count = $((number * count))"
    count=$((count+1))
done
===============
#!/bin/bash
count=1
while [ $count -le 5 ]
do
    echo "checking ssh service"
    systemctl status ssh
    sleep 2
    count=$((count+1))
done
================
#!/bin/bash
count=1
while [ $count -le 5 ]
do
    echo "Reading latest logs"
    tail -5 /var/log/syslog
    count=$((count+1))
done