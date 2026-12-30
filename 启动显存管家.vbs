Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
sh.CurrentDirectory = dir
' 优先使用 pwsh，其次系统自带 powershell，均以隐藏窗口模式(0)启动，零黑窗闪烁
On Error Resume Next
rc = sh.Run("cmd /c where pwsh >nul 2>nul", 0, True)
If Err.Number = 0 And rc = 0 Then
    ps = "pwsh.exe"
Else
    ps = "powershell.exe"
End If
On Error GoTo 0
cmd = ps & " -STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\VRAMManager.ps1"""
sh.Run cmd, 0, False
