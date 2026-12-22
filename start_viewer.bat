@echo off
rem ==========================================================================
rem start_viewer.bat — 一键启动 UAV Data Intelligence Platform
rem   双击即可：启动本地服务器（端口 8787）并自动打开浏览器。
rem 用法：
rem   start_viewer.bat                  使用默认数据根目录 C:\Data\20261130
rem   start_viewer.bat D:\UAVData       指定媒体数据根目录
rem 说明：Web 根目录自动取本脚本所在目录，因此整个文件夹克隆到
rem       任意机器后双击即可运行，无需修改任何路径。
rem ==========================================================================
title UAV Data Intelligence Platform
if "%~1"=="" (
    start "UAV Server (Port 8787)" powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1" -Port 8787
) else (
    start "UAV Server (Port 8787)" powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1" -DataRoot "%~1" -Port 8787
)
rem 等待服务器完成编译启动后再打开浏览器
timeout /t 4 /nobreak >nul
start "" "http://127.0.0.1:8787/"
pause