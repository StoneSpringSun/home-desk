' HomeDesk launcher - double click to start local service + app window
' Uses the built-in Edge/Chrome on Windows; no browser installation needed.
Option Explicit
Dim fso, ws, root, ps, svc, url, b, browsers, i, ok, http
Set fso = CreateObject("Scripting.FileSystemObject")
Set ws  = CreateObject("WScript.Shell")
root = fso.GetParentFolderName(WScript.ScriptFullName)
ps   = "powershell.exe"
svc  = root & "\03 " & Chr(26412) & Chr(22320) & Chr(26381) & Chr(21153) & ".ps1"
url  = "http://127.0.0.1:8397/"

If Not fso.FileExists(svc) Then
  MsgBox "Service script not found: " & svc, 16, "HomeDesk"
  WScript.Quit 1
End If

' Check whether the local service is already running
ok = False
On Error Resume Next
Set http = CreateObject("MSXML2.XMLHTTP")
http.Open "GET", url & "api/health", False
http.Send
If Err.Number = 0 Then
  If http.Status = 200 Then ok = True
End If
Err.Clear
On Error GoTo 0

If Not ok Then
  ws.CurrentDirectory = root
  ws.Run """" & ps & """ -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & svc & """", 0, False
  For i = 1 To 24
    WScript.Sleep 400
    ok = False
    On Error Resume Next
    Set http = CreateObject("MSXML2.XMLHTTP")
    http.Open "GET", url & "api/health", False
    http.Send
    If Err.Number = 0 Then
      If http.Status = 200 Then ok = True
    End If
    Err.Clear
    On Error GoTo 0
    If ok Then Exit For
  Next
End If

If Not ok Then
  MsgBox "Local service failed to start. Please run 03 service script manually.", 16, "HomeDesk"
  WScript.Quit 1
End If

' Prefer the built-in Edge/Chrome app window (no address bar, looks like a native desktop app)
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
  ws.Run """" & b & """ --app=""" & url & """ --window-size=1440,900", 1, False
Else
  ws.Run url, 1, False
End If
