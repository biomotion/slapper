#!/bin/sh
# tmo.sh SECONDS cmd args...  -- run cmd with a hard wall-clock timeout (SIGTERM, then SIGKILL)
secs=$1; shift
exec perl -e '$s=shift; $pid=fork(); if($pid==0){exec @ARGV or die "exec: $!"} $SIG{ALRM}=sub{kill "TERM",$pid; sleep 1; kill "KILL",$pid}; alarm $s; waitpid($pid,0); exit($?>>8)' "$secs" "$@"
