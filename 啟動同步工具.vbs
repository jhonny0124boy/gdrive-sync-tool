Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
baseDir = fso.GetParentFolderName(WScript.ScriptFullName)
ps1Path = fso.BuildPath(baseDir, "sync_gui.ps1")

If Not fso.FileExists(ps1Path) Then
    MsgBox "Cannot find sync_gui.ps1:" & vbCrLf & ps1Path, vbCritical, "Launch Error"
    WScript.Quit 1
End If

cmd = "powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1Path & """"
On Error Resume Next
sh.Run cmd, 0, False
If Err.Number <> 0 Then
    MsgBox "Failed to launch PowerShell GUI:" & vbCrLf & Err.Description, vbCritical, "Launch Error"
    WScript.Quit 1
End If
