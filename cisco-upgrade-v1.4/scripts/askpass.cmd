@echo off
rem Called by ssh.exe / scp.exe (SSH_ASKPASS) when the router asks for the password.
rem Prints ISR_PASSWORD from the environment. The password is never stored in a file.
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "[Console]::Out.Write($env:ISR_PASSWORD)"
