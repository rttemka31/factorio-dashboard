@echo off
title Factorio Dashboard
cd /d "%~dp0"

rem Open the page in the browser once the server has had a moment to start
start "" /b powershell -NoProfile -WindowStyle Hidden -Command "Start-Sleep 1; Start-Process 'http://localhost:3000'"

node server.js
pause
