# E1.7a helper: lists the actions (events / draw calls) of a RenderDoc capture.
# Run it inside RenderDoc's Python:   qrenderdoc.exe --python renderdoc_list_events.py
# Inputs (environment): OPTISCALER_RDC_FILE = capture path, OPTISCALER_RDC_OUT = text file to write.
# Output lines (ASCII): RDC_INSPECT_BEGIN / RDC_INFO / RDC_GROUP / RDC_ACTION ... / RDC_EVENTS total=.. draws=.. / RDC_INSPECT_DONE
# On any failure it writes RDC_INSPECT_ERROR <reason> and RDC_INSPECT_DONE, so the caller never waits for nothing.
import os
import sys
import traceback

out_path = os.environ.get("OPTISCALER_RDC_OUT", "")
rdc_path = os.environ.get("OPTISCALER_RDC_FILE", "")
lines = []


def emit(text):
    lines.append(str(text))


def flush_and_exit(code):
    try:
        with open(out_path, "w") as handle:
            handle.write("\n".join(lines) + "\n")
            handle.flush()
            os.fsync(handle.fileno())
    finally:
        os._exit(code)


def result_ok(result):
    if hasattr(result, "OK"):
        return result.OK()
    import renderdoc as rd
    return result == rd.ReplayStatus.Succeeded


def main():
    import renderdoc as rd
    emit("RDC_INSPECT_BEGIN file=%s" % rdc_path)
    cap = rd.OpenCaptureFile()
    result = cap.OpenFile(rdc_path, "", None)
    if not result_ok(result):
        emit("RDC_INSPECT_ERROR open_failed %s" % str(result))
        return 2
    emit("RDC_INFO driver=%s" % cap.DriverName())
    result, controller = cap.OpenCapture(rd.ReplayOptions(), None)
    if not result_ok(result):
        emit("RDC_INSPECT_ERROR replay_open_failed %s" % str(result))
        return 3
    sf = controller.GetStructuredFile()
    root = controller.GetRootActions()
    total = [0, 0, 0]  # actions, draws, clears
    group_rows = []

    def walk(action, depth, top_marker):
        flags = action.flags
        is_draw = bool(flags & rd.ActionFlags.Drawcall)
        is_clear = bool(flags & rd.ActionFlags.Clear)
        is_marker = bool(flags & (rd.ActionFlags.PushMarker | rd.ActionFlags.SetMarker | rd.ActionFlags.PopMarker))
        name = action.GetName(sf).replace("\n", " ").replace("\r", " ")
        if not is_marker:
            total[0] += 1
        if is_draw:
            total[1] += 1
        if is_clear:
            total[2] += 1
        emit("RDC_ACTION eid=%d depth=%d draw=%d clear=%d marker=%d name=%s" % (
            action.eventId, depth, int(is_draw), int(is_clear), int(is_marker), name))
        for child in action.children:
            walk(child, depth + 1, top_marker)

    for action in root:
        walk(action, 0, None)

    def count_draws(action):
        n = 1 if (action.flags & rd.ActionFlags.Drawcall) else 0
        for child in action.children:
            n += count_draws(child)
        return n

    def group_summary(action, depth):
        if action.children:
            emit("RDC_GROUP depth=%d draws=%d name=%s" % (depth, count_draws(action), action.GetName(sf).replace("\n", " ")))
            for child in action.children:
                group_summary(child, depth + 1)

    for action in root:
        group_summary(action, 0)
    emit("RDC_EVENTS total=%d draws=%d clears=%d" % (total[0], total[1], total[2]))
    controller.Shutdown()
    cap.Shutdown()
    return 0


code = 1
try:
    code = main()
except Exception:
    emit("RDC_INSPECT_ERROR exception %s" % traceback.format_exc().replace("\n", " | "))
    code = 4
emit("RDC_INSPECT_DONE code=%d" % code)
flush_and_exit(0)
