@echo off
setlocal
set QEMU="%~dp0tools\qemu\qemu-system-i386.exe"
set IMG="%~dp0build\jlitdos.img"

if not exist %IMG% (
    echo Building JLITDOS 6.22 disk image...
    python "%~dp0build.py"
)

set CDARG=-drive if=ide,index=2,media=cdrom
if not "%~1"=="" (
    echo Mounting CD-ROM ISO on Drive D: ^("%~1"^)...
    set CDARG=-cdrom "%~1"
)

echo Launching JLITDOS 6.22 in QEMU (16 MB RAM, VESA 2.0 SVGA, SB16 + OPL3, PS/2 Mouse, ATAPI CD-ROM D:)...
%QEMU% -L "%~dp0tools\qemu\share" ^
    -M pc -m 16M ^
    -drive file=%IMG%,format=raw,if=ide,index=0 ^
    %CDARG% ^
    -boot c ^
    -nic none ^
    -vga std ^
    -audiodev dsound,id=snd0 ^
    -device sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5 ^
    -device adlib,audiodev=snd0
