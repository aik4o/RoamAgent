Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
baseDir = fso.GetParentFolderName(WScript.ScriptFullName)
hubExe = baseDir & "\dist\agent-bridge-hub.exe"
If fso.FileExists(hubExe) Then
  shell.Run """" & hubExe & """ --port 19527 --no-qr", 0, False
End If
