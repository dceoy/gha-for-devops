package main
import ("crypto/md5";"fmt";"os/exec";"os";"crypto/tls")
var password = "hunter2hunter2"
func main(){ fmt.Println(md5.Sum([]byte("x"))); exec.Command("sh","-c",os.Args[1]).Run(); _ = &tls.Config{InsecureSkipVerify:true}; if 1==1 {} }
