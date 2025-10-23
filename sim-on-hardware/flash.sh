#!/bin/bash

set -e
set -x

ARDUPILOT_DIR="$HOME/rc/ardupilot"

COMMITISH="pr-4.6/tridge-Volanti95-Volanti-sim"
BOARD=CubeOrange

pushd "$ARDUPILOT_DIR"

cat >/tmp/defaults.parm <<"EOF"
SIM_OPOS_LAT -35.282401	
SIM_OPOS_LNG 149.005420
SIM_OPOS_ALT 582.089966
BRD_SAFETY_DEFLT 1
 
ARSPD_TYPE 100

EOF

cat >/tmp/extra.hwdef <<"EOF"
define DISABLE_WATCHDOG 0
EOF

#./Tools/scripts/sitl-on-hardware/sitl-on-hw.py \
#--board $BOARD \
#--vehicle plane \
#--extra-hwdef=/tmp/extra.hwdef \
#--defaults=/tmp/defaults.parm \
#--debug

#exit 0

git checkout "$COMMITISH"
git submodule update --init --recursive

./Tools/scripts/sitl-on-hardware/sitl-on-hw.py \
    --board $BOARD \
    --vehicle plane \
    --frame volanti \
    --simclass Volanti \
    --defaults=/tmp/defaults.parm \
    --debug

# don't attempt to use --extra-hwdef, it is broken

./Tools/scripts/uploader.py build/CubeOrange/bin/arduplane.apj

popd
