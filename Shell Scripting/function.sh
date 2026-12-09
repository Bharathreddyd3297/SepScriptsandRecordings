greet_user(){
    local username=$1
    local role="${2:-guest}"

    echo "----------------------"
    echo "Hello, $username!"
    echo "your assigned role is: $role"
    echo "======================" 
}

echo "starting the script"
greet_user "Bharath" "Devops Engineer"
greet_user "Bob"
greet_user "Charlie" "System Admin"
echo "script completed"


