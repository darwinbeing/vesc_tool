# The displays Dash35B, Dash35S and Dash16 for the Virtual VESC, see README.md.
# Only with LispBM (vesc_tool.pro: !no_lispbm).
target_sources(vesc_tool PRIVATE
    dashcli.cpp dashcli.h
    dashsim.cpp dashsim.h
    rv32.cpp rv32.h
    guest/dash_host.h
    dashcheck.cpp
    dashcheck.h
)
vt_add_qrc(dashsim.qrc)
