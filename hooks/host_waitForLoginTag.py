# waitForLoginTag hook for LiberNT. Host-side python, exec()'d into
# build.py's globals, so build.py functions are bare names.
#
# LiberNT puts only freeldr / kernel debug output on COM1, never a shell,
# so there is no login prompt for the engine's waitForText() to find. A
# waitForLoginTag hook short-circuits start_and_wait() entirely, which also
# disables the engine's own VM_LOGIN_MAX_SECONDS bound and boot reroll --
# so the bound below is ours to carry, and it is fatal.
#
# What "ready" means: the anyvmtd service (registered offline by
# hooks/host_prepareImage.sh) answers the conf's VM_TELNET_PROBE_CMD on the
# hostfwd port. On the very first boot of a fresh image the service starts
# before Winsock is usable (socket() -> WSAEINVAL 10022); anyvmtd retries
# for up to 10 minutes instead of exiting, so the first boot is normally
# enough. If it is not, ONE ACPI power cycle follows -- the second boot of
# a probe image always listened at once -- and only then does the build
# fail. Both waits photograph the screen before giving up: a LiberNT Debug
# build that stops early stops on a blue screen whose text (STOP code +
# backtrace) is the entire diagnosis.

_lnt_tries = int(env("VM_TELNET_MAX_RETRIES") or 90)


def _lnt_shot(name):
    _p = wf(name)
    try:
        qmon("screendump %s" % _p)
        time.sleep(2)
        log("libernt: screen captured to %s (%d bytes)"
            % (_p, os.path.getsize(_p)))
    except Exception as _e:
        log("libernt: could not capture the screen: %s" % _e)
    return _p


log("libernt waitForLoginTag: waiting for anyvmtd on the telnet hostfwd "
    "(up to %d probes, ~10 s apart)" % _lnt_tries)

if not _wait_telnet(max_retries=_lnt_tries):
    _lnt_first = _lnt_shot("boot1-timeout.ppm")
    log("libernt waitForLoginTag: no answer on the first boot -- one ACPI "
        "power cycle, then one more wait (screen of the first boot: %s)"
        % _lnt_first)
    if isRunning() == 0:
        shutdownVM()
    _wait_vm_down(what="libernt power cycle", poll=5, max_seconds=300)
    closeConsole()
    if startVM() != 0:
        log("FATAL: libernt: could not restart the VM for the second boot")
        sys.exit(1)
    time.sleep(2)
    openConsole()
    if not _wait_telnet(max_retries=_lnt_tries):
        _lnt_second = _lnt_shot("boot2-timeout.ppm")
        log("FATAL: libernt never answered on the telnet channel, even after "
            "a second boot. %s and %s show the screens; C:\\anyvm\\anyvmtd.log "
            "in the image records the listener's attempts."
            % (_lnt_first, _lnt_second))
        # Leaving QEMU running would keep the qcow2 write-locked and make the
        # image impossible to inspect afterwards.
        destroyVM()
        sys.exit(1)

log("libernt waitForLoginTag: guest is reachable")
