@echo off
cd /d "%~dp0"
setlocal
rem Go 1.27.5, Windows x64
set GO111MODULE=off
set CGO_ENABLED=0
set GOARCH=amd64
go test ./mf || exit /b 1
go build -trimpath -ldflags "-s -w" -o ACIncidentRecorder\ACIRCapture.exe ./mf
