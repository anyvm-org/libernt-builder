# enablessh hook for LiberNT (VM_TRANSPORT=telnet). Host-side python,
# exec()'d into build.py's globals.
#
# There is no sshd to enable and nothing left to start: the anyvmtd service
# was registered offline by hooks/host_prepareImage.sh and the
# waitForLoginTag hook already waited for it to answer. main() nonetheless
# REQUIRES an enablessh hook for a telnet-transport guest -- it aborts when
# none ran -- and the useful work here is proving that what answered is the
# REGISTERED SERVICE, so the exported image comes up reachable under
# anyvm.py too, and that the payload --sync tar relies on is in place.
#
# Marker convention: cmd.exe echoes nothing of what it reads from the pipe,
# but a marker that could appear in the command line itself is still
# avoided -- the caret is cmd's escape character, so `echo foo^-ok` prints
# "foo-ok" while the command text carries the caret.

log("libernt enablessh: verifying the anyvmtd service and the payload")

_lnt_ok, _lnt_text = telnet_exec([
    "ver",
    "sc query anyvmtd",
    "if exist C:\\anyvm\\work echo workdir^-ok",
    "if exist C:\\anyvm\\anyvmtd.exe echo payload^-ok",
    # A real round trip through busybox tar (what --sync tar runs), not
    # just "the file exists": create an archive of the empty work dir and
    # list it back.
    "cd /d C:\\anyvm\\work && C:\\anyvm\\tar.exe -cf C:\\anyvm\\t.tar . "
    "&& C:\\anyvm\\tar.exe -tf C:\\anyvm\\t.tar && del C:\\anyvm\\t.tar "
    "&& echo tar^-ok",
    "type C:\\anyvm\\anyvmtd.log",
], settle=5.0)

log("libernt enablessh transcript:\n%s" % _lnt_text)


def _lnt_fail(msg):
    # Stop QEMU before failing: build.py does not tear the VM down when a
    # hook exits, and a live QEMU keeps the qcow2 write-locked and the
    # hostfwd port taken, so the failed image could not even be inspected.
    log("FATAL: libernt enablessh: " + msg)
    destroyVM()
    sys.exit(1)


if not _lnt_ok:
    _lnt_fail("the telnet session dropped mid-check")

for _lnt_marker in ("workdir-ok", "payload-ok", "tar-ok"):
    if _lnt_marker not in _lnt_text:
        _lnt_fail("marker %r missing -- the guest is answering but the "
                  "anyvm payload is not usable" % _lnt_marker)

# `sc query` prints the state as "STATE : 4  RUNNING". Match THAT line, not
# the word anywhere: the transcript also carries anyvmtd.log, whose
# "running standalone" line is exactly the non-service case this check
# exists to reject. Requiring the service state (not merely that something
# answers on 23) is what proves the offline hive registration took, i.e.
# the channel survives a reboot.
if not re.search(r"STATE\s*:\s*4\s+RUNNING", _lnt_text):
    _lnt_fail("`sc query anyvmtd` does not report STATE 4 RUNNING. "
              "Something answers on port 23, but it is not the registered "
              "service, so the exported image could come up unreachable "
              "under anyvm.py.")

log("libernt enablessh: anyvmtd is a running service; channel is durable")
