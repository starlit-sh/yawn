#!/bin/bash
# Whether this Yawn offers an agent in the cloud, read from the list `offered` in WakeAgents.swift. Only then it needs its link.
#   scripts/offers-agents.sh      says "yes" or "no"
set -euo pipefail

perl -0ne '
    /static let offered: \[WakePlatform\] = \[(.*?)\]/s or die "offers-agents: no list of offered agents in WakeAgents.swift\n";
    my $list = $1; $list =~ s{//[^\n]*}{}g; print $list =~ /\.\w/ ? "yes\n" : "no\n";
' "$(cd "$(dirname "$0")/.." && pwd -P)/Sources/YawnCore/WakeAgents.swift"
