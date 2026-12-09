#!/bin/bash
Name="Bharath"
echo “welcome $Name”
mkdir $Name
touch $Name.txt
echo “$Name joined the session”



#!/bin/bash
name=”Bharath”
city=”HYD”
course=”shellscripting”
echo $name
echo $city
echo $course


#!/bin/bash
host=$(hostname)
echo $host
user=$(whoami)
echo $user
date=$(date)
echo $date


#!/bin/bash
number=100
if [ $number -gt 50 ]
then
echo "$number is greater than 50"
else
echo "$number is lessthan or eaual to 50"
fi


#!/bin/bash
age=18
if [ $age -ge 18 ]
then
echo "eligible to vote"
else
echo "not eligible"
fi


#!/bin/bash
disk=$(df -h / | awk 'NR==2 {print $5}' | tr -d '%')
if [ $disk -gt 80 ]
then
    echo "disk usage is high"
else
    echo "disk usage is normal"
fi