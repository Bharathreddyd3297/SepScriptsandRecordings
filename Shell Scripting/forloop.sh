#!/bin/bash
for number in 1 2 3 4 5
do
    echo $number
done

===========
#!/bin/bash
echo "creating project structure"
for dir in dev test stage production backup logs
do
    mkdir -p $dir
    echo "$dir directory is created"
done
echo "Project set up is completed"
==========
#!/bin/bash
echo "========filesystem usage"
for mount in / /home /tmp
do
    df -h $mount
done
================
#!/bin/bash
environments="dev test stage uat prod"
for env in $environments
do
    echo "deploying in $env infra"
done