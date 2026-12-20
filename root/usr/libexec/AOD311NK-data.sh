#!/bin/sh
# Production wrapper: live mode, UCI config, private runtime state under /tmp.
umask 077
export AOD311NK_LIVE=1
exec /usr/bin/ucode /usr/libexec/AOD311NK-data.uc "$@"
