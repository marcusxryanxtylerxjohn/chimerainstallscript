how to use


first get the iso and put it on the usb

then login as root pass is chimera

then connect to wifi using nmcli or nmtui (not needed for ethernet)

after that make sure that the script has its dependencies by running this: apk update && apk add bash parted dosfstools btrfs-progs

then run curl -fsSL [https://raw.githubusercontent.com/marcusxryanxtylerxjohn/chimerainstallscript/main/chimerainstall.sh](https://raw.githubusercontent.com/marcusxryanxtylerxjohn/chimerainstallscript main/chimerainstall.sh) -o chimerainstall.sh
then run chmod +x chimerainstall.sh
then run ./chimerainstall.sh

then u done
