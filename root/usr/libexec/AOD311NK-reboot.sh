#!/bin/sh
# ODU reboot helper (Nokia 5G32-A WebUI).
# Live reboot is not enabled: the endpoint has not been validated against this
# ODU and a reboot would drop the mobile link. Kept as a safe no-op stub.
printf '{"result":false,"error":"ODU reboot is not enabled"}\n'
