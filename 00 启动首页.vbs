' HomeDesk v2.0 launcher
' Double click: start local service (PowerShell 5.1, hidden) + open app window with built-in Edge/Chrome.
' No browser download, no Python, no admin rights needed.
Option Explicit
Dim fso, ws, root, svc, url, i, b, browsers, f
Set fso = CreateObject("Scripting.FileSystemObject")
Set ws  = CreateObject("WScript.Shell")
root = fso.GetParentFolderName(WScript.ScriptFullName)
url  = "http://127.0.0.1:8397/"

Function ServiceOnline()
  Dim h
  ServiceOnline = False
  On Error Resume Next
  Set h = CreateObject("MSXML2.XMLHTTP")
  h.Open "GET", url & "api/health", False
  h.Send
  If Err.Number = 0 Then
    If h.Status = 200 Then ServiceOnline = True
  End If
  Err.Clear
  On Error GoTo 0
End Function

svc = ""
For Each f In fso.GetFolder(root).Files
  If LCase(fso.GetExtensionName(f.Name)) = "ps1" And Left(f.Name, 2) = "03" Then svc = f.Path
Next

If svc = "" Then
  MsgBox "Local service script (03 *.ps1) not found in:" & vbCrLf & root, 16, "HomeDesk"
  WScript.Quit 1
End If

If Not ServiceOnline() Then
  ws.CurrentDirectory = root
  ws.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & svc & """", 0, False
  For i = 1 To 30
    WScript.Sleep 400
    If ServiceOnline() Then Exit For
  Next
End If

If Not ServiceOnline() Then
  MsgBox "Local service failed to start." & vbCrLf & vbCrLf & "Please run this command in PowerShell to see the error:" & vbCrLf & "powershell -ExecutionPolicy Bypass -File """ & svc & """", 16, "HomeDesk"
  WScript.Quit 1
End If

browsers = Array( _
  "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe", _
  "C:\Program Files\Microsoft\Edge\Application\msedge.exe", _
  "C:\Program Files\Google\Chrome\Application\chrome.exe", _
  "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe", _
  ws.ExpandEnvironmentStrings("%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe") _
)
b = ""
For i = 0 To UBound(browsers)
  If fso.FileExists(browsers(i)) Then
    b = browsers(i)
    Exit For
  End If
Next

If b <> "" Then
  ws.Run """" & b & """ --app=""" & url & """ --window-size=1440,940", 1, False
Else
  ws.Run url, 1, False
End If
