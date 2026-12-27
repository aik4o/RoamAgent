Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
On Error Resume Next
proxyEnable = shell.RegRead("HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings\ProxyEnable")
proxyServer = shell.RegRead("HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings\ProxyServer")
On Error GoTo 0
Set procEnv = shell.Environment("Process")
If proxyEnable = 1 And Len(proxyServer) > 0 And InStr(proxyServer, "=") = 0 Then
  If InStr(proxyServer, "://") = 0 Then proxyServer = "http://" & proxyServer
  procEnv("HTTP_PROXY") = proxyServer
  If Len(procEnv("HTTPS_PROXY")) = 0 Then
    procEnv("HTTPS_PROXY") = proxyServer
    procEnv("ROAM_HUB_ADDED_HTTPS_PROXY") = "1"
  End If
  procEnv("NO_PROXY") = "127.0.0.1,localhost"
End If
agEnvPath = shell.ExpandEnvironmentStrings("%USERPROFILE%") & "\.agent-bridge\antigravity-live.env"
If fso.FileExists(agEnvPath) Then
  Set agFile = fso.OpenTextFile(agEnvPath, 1)
  Do Until agFile.AtEndOfStream
    ln = Trim(agFile.ReadLine)
    eqPos = InStr(ln, "=")
    If eqPos > 1 Then
      k = Trim(Left(ln, eqPos - 1))
      v = Trim(Mid(ln, eqPos + 1))
      If Len(k) > 0 And Len(v) > 0 Then procEnv(k) = v
    End If
  Loop
  agFile.Close
End If
baseDir = fso.GetParentFolderName(WScript.ScriptFullName)
hubExe = baseDir & "\dist\agent-bridge-hub.exe"
If fso.FileExists(hubExe) Then
  shell.Run """" & hubExe & """ --port 19527 --no-qr", 0, False
End If
