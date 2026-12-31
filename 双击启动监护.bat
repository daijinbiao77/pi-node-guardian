@echo off
title 笑笑派节点工作室-Pi节点守护管家
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0PiNodeWatchdog.ps1"
pause
