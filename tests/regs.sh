#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Which settings does the switch have that the driver may never have written?
#
# The vendor SDK says where a register is and what its bits mean, but seldom what is in it after power-on, and the boot loader
# changes some. This prints a fixed list of them per family, one line each, with their names from the SDK. It only reads, and
# only settings: no counters, nothing that reading clears, no MAC addresses. The output can go into a public issue as it is.
#
# Usage: bash regs.sh [<group> ...]    pie queues storm l2 flood vlan, all without an argument
#   Run it right after a cold boot, and again after the tests: a diff of both shows what they left behind.
#   It reads with devmem, or without that through debugfs (the default images have only the latter). VIA=debugfs: always that way
#   "00000000*12" stands for the same value twelve times
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
BASE=0x1b000000

# <family> <group> <name> <offset> <words>, made from the register lists of the SDK
TABLE='
838 pie METER_GLB_CTRL 0x4b08 1
838 pie DMY_REG27 0x3378 1
838 pie ACL_GLB_LOOKUP_CTRL 0x61e0 1
838 pie ACL_BLK_LOOKUP_CTRL 0x6100 1
838 pie ACL_BLK_PWR_CTRL 0x6104 1
838 pie ACL_PORT_LOOKUP_CTRL 0x616c 29
838 pie ACL_BLK_GROUP_CTRL 0x615c 1
838 pie ACL_BLK_TMPLTE_CTRL 0x6108 12
838 pie ACL_TMPLTE_CTRL 0x6138 9
838 queues FC_DROP_THR 0xcf60 1
838 queues FC_GLB_HI_THR 0xcf64 1
838 queues FC_GLB_LO_THR 0xcf68 1
838 queues FC_GLB_FCOFF_HI_THR 0xcf6c 1
838 queues FC_GLB_FCOFF_LO_THR 0xcf70 1
838 queues FC_P_HI_THR 0xcf7c 4
838 queues FC_P_LO_THR 0xcf8c 4
838 queues FC_P_FCOFF_HI_THR 0xcf9c 4
838 queues FC_P_FCOFF_LO_THR 0xcfac 4
838 queues FC_P_EGR_THR 0xb7f0 2
838 queues FC_P_EGR_DROP_CTRL 0x6b1c 29
838 queues FC_P_EGR_DROP_THR 0xb7f8 4
838 queues FC_Q_EGR_DROP_THR 0xb808 16
838 storm STORM_CTRL_CTRL 0x4700 1
838 storm STORM_CTRL_LB_TICK_TKN_CTRL 0x4704 2
838 storm STORM_CTRL_BURST 0x4874 4
838 storm STORM_CTRL_LB_CTRL 0x4884 29
838 storm STORM_CTRL_PORT_BC 0x4800 29
838 l2 L2_CTRL_0 0x3200 1
838 l2 L2_CTRL_1 0x3204 1
838 l2 L2_FLD_PMSK 0x3288 1
838 l2 L2_LRN_CONSTRT 0x329c 1
838 flood RMA_CTRL_0 0x4300 1
838 flood RMA_CTRL_1 0x4304 1
838 flood RMA_BPDU_FLD_PMSK 0x4348 1
838 vlan VLAN_CTRL 0x3a74 1
838 vlan VLAN_PORT_IGR_FLTR 0x3a7c 2
838 vlan VLAN_PORT_EGR_FLTR 0x3a84 1
838 vlan VLAN_PORT_TAG_STS_CTRL 0xa530 29
838 vlan PORT_ISO_CTRL 0x4100 29
839 pie METER_GLB_CTRL 0x1300 1
839 pie ACL_CTRL 0x1288 1
839 pie ACL_BLK_LOOKUP_CTRL 0x1280 1
839 pie PS_ACL_PWR_CTRL 0x049c 1
839 pie ACL_BLK_GROUP_CTRL 0x12ec 1
839 pie ACL_BLK_RESULT_CTRL 0x12f0 1
839 pie ACL_BLK_TMPLTE_CTRL 0x128c 18
839 pie ACL_TMPLTE_CTRL 0x4200 9
839 queues FC_DROP_THR 0x702c 1
839 queues FC_GLB_HI_THR 0x7030 1
839 queues FC_GLB_LO_THR 0x7034 1
839 queues FC_GLB_FCOFF_HI_THR 0x7038 1
839 queues FC_GLB_FCOFF_LO_THR 0x703c 1
839 queues FC_P_THR_SET_SEL 0x7040 4
839 queues FC_P_HI_THR 0x7050 4
839 queues FC_P_LO_THR 0x7060 4
839 queues FC_P_FCOFF_HI_THR 0x7070 4
839 queues FC_Q_EGR_DROP_THR 0x6040 8
839 queues FC_CPUQ_EGR_DROP_THR 0x6060 8
839 queues FC_EGR_DROP_CTRL 0x1158 1
839 queues FC_FLD_HOL_PRVNT_CTRL 0x4308 1
839 queues WRED_GLB_CTRL 0x6080 1
839 queues WRED_PORT_THR_CTRL 0x6084 3
839 queues WRED_QUEUE_THR_CTRL 0x6090 24
839 storm STORM_CTRL_CTRL 0x1800 1
839 storm STORM_CTRL_LB_TICK_TKN_CTRL 0x1804 2
839 storm STORM_CTRL_PORT_BC 0x1b9c 104
839 storm STORM_CTRL_PORT_BC_RATE_10G 0x182c 2
839 storm STORM_CTRL_PORT_BC_BURST_10G 0x1844 2
839 l2 L2_CTRL_0 0x3800 1
839 l2 L2_CTRL_1 0x3804 1
839 l2 L2_FLD_PMSK 0x38ec 1
839 l2 L2_LRN_CONSTRT 0x3910 1
839 flood RMA_CTRL_0 0x1200 1
839 flood RMA_CTRL_1 0x1204 1
839 flood RMA_CTRL_2 0x1208 1
839 flood RMA_CTRL_3 0x120c 1
839 flood RMA_BPDU_FLD_PMSK 0x125c 2
839 vlan VLAN_CTRL 0x26d4 1
839 vlan VLAN_PORT_IGR_FLTR 0x27b4 4
839 vlan VLAN_PORT_EGR_FLTR 0x27c4 2
839 vlan VLAN_PORT_TAG_STS_CTRL 0x6828 53
839 vlan PORT_ISO_CTRL 0x1400 106
930 pie ACL_CTRL 0xa494 1
930 pie PIE_CTRL 0xa77c 1
930 pie ACL_PORT_LOOKUP_CTRL 0xa784 29
930 pie PIE_BLK_LOOKUP_CTRL 0xa5a0 1
930 pie PIE_BLK_PHASE_CTRL 0xa5a4 1
930 pie PIE_BLK_GROUP_CTRL 0xa5e4 16
930 pie PIE_BLK_TMPLTE_CTRL 0xa624 16
930 pie PIE_TMPLTE_CTRL 0xa5a8 15
930 pie METER_GLB_CTRL 0xa0a0 1
930 queues FC_CTRL 0xd800 1
930 queues FC_GLB_SYS_UTIL_THR 0xd878 1
930 queues FC_GLB_DROP_THR 0xd87c 1
930 queues FC_GLB_HI_THR 0xd880 1
930 queues FC_GLB_LO_THR 0xd884 1
930 queues FC_GLB_FCOFF_HI_THR 0xd888 1
930 queues FC_GLB_FCOFF_LO_THR 0xd88c 1
930 queues FC_PORT_HI_THR 0xd8a4 4
930 queues FC_PORT_LO_THR 0xd8b4 4
930 queues FC_PORT_FCOFF_HI_THR 0xd8c4 4
930 queues FC_PORT_FCOFF_LO_THR 0xd8d4 4
930 queues FC_PORT_GUAR_THR 0xd8e4 4
930 queues FC_PORT_THR_SET_SEL 0xd8f4 2
930 queues FC_PORT_EGR_DROP_CTRL 0xc380 29
930 queues FC_HOL_PRVNT_CTRL 0xc3f4 1
930 queues FC_Q_EGR_DROP_THR 0x791c 48
930 queues FC_CPU_Q_EGR_DROP_THR 0x7dc0 32
930 queues FC_PORT_EGR_DROP_THR_SET_SEL 0x79dc 2
930 storm STORM_CTRL 0x8a60 1
930 storm STORM_LB_CTRL 0x8a64 1
930 storm STORM_LB_PPS_CTRL 0x8a68 1
930 storm STORM_LB_PROTO_CTRL 0x98a0 1
930 storm STORM_PORT_CTRL 0x8a6c 1
930 storm STORM_PORT_BC_CTRL 0x8c50 58
930 l2 L2_CTRL 0x8fd8 1
930 l2 L2_AGE_CTRL 0x8fdc 1
930 l2 L2_UNKN_UC_FLD_PMSK 0x9064 1
930 l2 L2_BC_FLD_PMSK 0x9068 1
930 l2 L2_LRN_CONSTRT_CTRL 0x909c 1
930 flood RMA_CTRL_0 0x9e60 1
930 flood RMA_CTRL_1 0x9e64 1
930 flood RMA_CTRL_2 0x9e68 1
930 flood RMA_FLD_PMSK 0x9f14 1
930 flood RMA_BPDU_FLD_PMSK 0x9f18 1
930 flood RMA_EAPOL_FLD_PMSK 0x9f1c 1
930 flood RMA_LLDP_FLD_PMSK 0x9f24 1
930 flood RMA_USR_DEF_FLD_PMSK 0x9f20 1
930 vlan VLAN_CTRL 0x82d4 1
930 vlan VLAN_PORT_IGR_FLTR 0x83c0 2
930 vlan VLAN_PORT_EGR_FLTR 0x83c8 1
930 vlan PORT_ISO_RESTRICT_ROUTE_CTRL 0xa8a0 1
930 vlan VLAN_PORT_TAG_STS_CTRL 0xce24 29
931 pie ACL_CTRL 0x8c24 1
931 pie PIE_CTRL 0x42dc 1
931 pie ACL_PORT_LOOKUP_CTRL 0x44f8 56
931 pie PIE_BLK_LOOKUP_CTRL 0x4180 1
931 pie PIE_BLK_PHASE_CTRL 0x4184 4
931 pie PIE_BLK_GROUP_CTRL 0x4194 32
931 pie PIE_BLK_TMPLTE_CTRL 0x4214 32
931 pie PIE_TMPLTE_CTRL 0x4294 15
931 pie METER_GLB_CTRL 0x411c 1
931 queues FC_CTRL 0x5048 1
931 queues FC_GLB_SYS_UTIL_THR 0x5130 1
931 queues FC_GLB_DROP_THR 0x5134 1
931 queues FC_GLB_HI_THR 0x5138 1
931 queues FC_GLB_LO_THR 0x513c 1
931 queues FC_GLB_FCOFF_HI_THR 0x5140 1
931 queues FC_GLB_FCOFF_LO_THR 0x5144 1
931 queues FC_PORT_HI_THR 0x515c 4
931 queues FC_PORT_LO_THR 0x516c 4
931 queues FC_PORT_FCOFF_HI_THR 0x517c 4
931 queues FC_PORT_FCOFF_LO_THR 0x518c 4
931 queues FC_PORT_GUAR_THR 0x519c 4
931 queues FC_PORT_THR_SET_SEL 0x51ac 4
931 queues FC_PORT_EGR_DROP_CTRL 0xa800 57
931 queues FC_HOL_PRVNT_CTRL 0xa8e4 1
931 queues FC_Q_EGR_DROP_THR 0x2618 36
931 queues FC_CPU_Q_EGR_DROP_THR 0x26a8 32
931 queues FC_PORT_EGR_DROP_THR_SET_SEL 0x2728 4
931 storm STORM_CTRL 0xb000 1
931 storm STORM_LB_CTRL 0xb004 1
931 storm STORM_LB_PPS_CTRL 0xb008 1
931 storm STORM_LB_PROTO_CTRL 0xa000 1
931 storm STORM_PORT_CTRL 0xb00c 2
931 storm STORM_PORT_BC_CTRL 0xb3c4 114
931 l2 L2_CTRL 0xc800 1
931 l2 L2_AGE_CTRL 0xc804 1
931 l2 L2_UNKN_UC_FLD_PMSK 0xc8f4 2
931 l2 L2_BC_FLD_PMSK 0xc8fc 2
931 l2 L2_LRN_CONSTRT_CTRL 0xc964 1
931 flood RMA_CTRL_0 0x8800 1
931 flood RMA_CTRL_1 0x8804 1
931 flood RMA_CTRL_2 0x8808 1
931 flood RMA_FLD_PMSK 0x8948 2
931 flood RMA_BPDU_FLD_PMSK 0x8950 2
931 flood RMA_EAPOL_FLD_PMSK 0x8958 2
931 flood RMA_LLDP_FLD_PMSK 0x8960 2
931 flood RMA_USR_DEF_FLD_PMSK 0x8968 2
931 vlan VLAN_CTRL 0x94e4 1
931 vlan VLAN_PORT_IGR_FLTR 0x96b4 4
931 vlan VLAN_PORT_EGR_FLTR 0x96c4 2
931 vlan PORT_ISO_RESTRICT_ROUTE_CTRL 0x8100 1
931 vlan VLAN_PORT_TAG_CTRL 0x4860 57
'

sys=$(sed -n 's/^system type[^:]*: *//p' /proc/cpuinfo)
case "$sys" in
	*RTL838*|*RTL833*) FAM=838 ;;
	*RTL839*|*RTL835*) FAM=839 ;;
	*RTL930*) FAM=930 ;;
	*RTL931*) FAM=931 ;;
	*) echo "SKIP: not one of the four families: ${sys:-no system type in /proc/cpuinfo}"; exit 0 ;;
esac

VIA=${VIA:-devmem}
[ "$VIA" = devmem ] && ! { command -v devmem >/dev/null && [ -e /dev/mem ]; } && VIA=debugfs
if [ "$VIA" = debugfs ]; then
	[ -d /sys/kernel/debug/regmap ] || mount -t debugfs none /sys/kernel/debug 2>/dev/null
	for DBG in /sys/kernel/debug/regmap/*ethernet-switch@*1b000000/registers; do [ -e "$DBG" ] && break; done
	[ -e "$DBG" ] || { echo "SKIP: neither devmem nor the registers of the switch in /sys/kernel/debug/regmap"; exit 0; }
fi

# <offset> <words>: the values, one per line. debugfs has a line of 15 characters per register, so that dd reads no others
words() {
	local i
	if [ "$VIA" = devmem ]; then
		for ((i = 0; i < $2; i++)); do devmem $((BASE + $1 + 4 * i)) 32 || return 1; done | sed 's/^0x//'
	else
		dd if="$DBG" bs=15 skip=$(($1 / 4)) count="$2" 2>/dev/null | awk -v a=$(($1)) '
			{if ($1 != sprintf("%04x:", a)) exit 1; a += 4; print $2}'
	fi
}

echo "# regs.sh, $sys, $(sed -n "s/^DISTRIB_REVISION='\(.*\)'/\1/p" /etc/openwrt_release 2>/dev/null), up $(cut -d. -f1 /proc/uptime) s, by $VIA"
bad=0
while read -r fam group name off n; do
	[ "$fam" = $FAM ] || continue
	[ $# = 0 ] || case " $* " in *" $group "*) ;; *) continue ;; esac
	v=$(words "$off" "$n" | tr 'A-F' 'a-f')
	if [ "$(echo "$v" | grep -c '^[0-9a-f]\{8\}$')" != "$n" ]; then
		bad=$((bad + 1)); echo "$group $name $off: not read"; continue
	fi
	echo "$v" | awk -v h="$group $name $off:" '
		function out() {if (c) h = h " " p (c > 1 ? "*" c : "")}
		{if (c && $1 "" == p "") {c++; next} out(); p = $1; c = 1}	# as text: 00001e10 is no number
		END {out(); print h}'
done <<EOF
$TABLE
EOF
[ $bad = 0 ] || echo "NOTE: $bad registers were not read"
exit 0
