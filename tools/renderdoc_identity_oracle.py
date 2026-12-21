# E1.7b: RenderDoc identity oracle for objective (a): which draw / primitive wrote each pixel of the ORIGINAL G-buffer pass.
# Run inside RenderDoc's Python:   qrenderdoc.exe --python renderdoc_identity_oracle.py
#
# Method (independent of the demo's own identity pass):
#   1. Open the .rdc, find the marker group named *GBufferFill*, collect its draw calls (event ids).
#   2. For every draw (SetFrameEvent) rebuild the SAME normalized draw hash as TemporalDiagnostics.cpp compute_draw_hashes:
#        FNV-1a64 (offset 14695981039346656037, prime 1099511628211) folded to 32 bits (h ^ h>>32, 0 -> 1) over
#          materialID (u32 LE), groupHash (u64 LE), indexStart, vertexStart, indexCount (u32 LE each), SHA-256 hex (64 chars) of the
#          instance transform, where groupHash = FNV-1a64 over the SHA-256 hex (64 chars) of the WHOLE index buffer, the whole POSITION
#          vertex buffer and the whole TEXCOORD1 (UV) vertex buffer.
#      materialID comes from the pixel-shader constant block c_Material (MaterialConstants.materialID, last int of the 64-byte block),
#      the buffers from the bound index / vertex buffers (input elements POS, UV, TRANSFORM0), indexStart / vertexStart / indexCount
#      from the draw (indexOffset, baseVertex, numIndices), the transform = 48 bytes (float3x4) at vbOffset + instanceOffset * 96
#      of the TRANSFORM vertex buffer (stride 96 = transform + previous transform), exactly like the demo (firstInstance * 2 * 48).
#   3. For each sample pixel use PixelHistory on the G-buffer slot-0 target and on the depth target; the LAST modification whose event
#      is a GBufferFill draw and that Passed() (no depth/stencil/scissor/discard/sample-mask failure) is the draw that wrote the
#      final value; its primitiveID is the SV_PrimitiveID (draw relative). PixelHistory only reports events up to the current
#      event, so the frame event is set to the last GBufferFill draw first.
#   4. Compare with the demo's identity sample (gbuffer-identity-sample.txt: material, primitive, draw_hash per pixel).
# Coordinates: identity sample x = column, y = row of the 320x180 render grid, origin TOP-LEFT, no offset (the G-buffer targets
# of the capture are 320x180 with viewport 0,0,320,180); PixelHistory uses top-left x,y too. Same numbers, no transformation.
#
# Inputs (environment): OPTISCALER_RDC_FILE, OPTISCALER_RDC_OUT (log), OPTISCALER_ORACLE_SAMPLE (identity sample file),
#   OPTISCALER_ORACLE_PIXELS_OUT (one line per sample pixel), OPTISCALER_ORACLE_MISMATCH_OUT (one line per mismatch),
#   OPTISCALER_ORACLE_MUTATION = None | ShiftX | SwapHash (perturbs the COMPARISON INPUT only: ShiftX queries RenderDoc at x+1;
#   SwapHash swaps the expected draw hash of two sample rows).
# Output lines (ASCII): ORACLE_BEGIN ... ORACLE_DRAW ... ORACLE_PIXEL ... IDENTITY_ORACLE compared=N draw_mismatches=M
#   prim_mismatches=K unresolved=U ... / ORACLE_DONE code=<n>. On failure: ORACLE_ERROR <reason>.
import hashlib
import os
import re
import struct
import sys
import traceback

out_path = os.environ.get("OPTISCALER_RDC_OUT", "")
rdc_path = os.environ.get("OPTISCALER_RDC_FILE", "")
sample_path = os.environ.get("OPTISCALER_ORACLE_SAMPLE", "")
pixels_out = os.environ.get("OPTISCALER_ORACLE_PIXELS_OUT", "")
mismatch_out = os.environ.get("OPTISCALER_ORACLE_MISMATCH_OUT", "")
mutation = os.environ.get("OPTISCALER_ORACLE_MUTATION", "None") or "None"
lines = []

MASK64 = 0xFFFFFFFFFFFFFFFF
FNV_BASIS = 14695981039346656037
FNV_PRIME = 1099511628211


def emit(text):
    lines.append(str(text))


def write_file(path, content_lines):
    if not path:
        return
    with open(path, "w") as handle:
        handle.write("\n".join(content_lines) + "\n")
        handle.flush()
        os.fsync(handle.fileno())


def flush_and_exit(code):
    try:
        write_file(out_path, lines)
    finally:
        os._exit(code)


def result_ok(result):
    if hasattr(result, "OK"):
        return result.OK()
    import renderdoc as rd
    return result == rd.ReplayStatus.Succeeded


def fnv(h, data):
    for b in data:
        h ^= b
        h = (h * FNV_PRIME) & MASK64
    return h


def fold32(h):
    folded = (h ^ (h >> 32)) & 0xFFFFFFFF
    return folded if folded != 0 else 1


def sha_hex(data):
    return hashlib.sha256(bytes(data)).hexdigest()


def parse_sample(path):
    rows = []
    pattern = re.compile(r"event=gbuffer_identity_sample set=(\S+) view=(\S+) x=(\d+) y=(\d+) kind=(\S+) material=(\d+) "
                         r"primitive=(\d+) draw_hash=([0-9A-Fa-f]{8}) count=(\d+)")
    for raw in open(path, "r"):
        m = pattern.search(raw)
        if not m:
            continue
        rows.append({"set": m.group(1), "view": m.group(2), "x": int(m.group(3)), "y": int(m.group(4)), "kind": m.group(5),
                     "material": int(m.group(6)), "primitive": int(m.group(7)), "hash": m.group(8).upper(),
                     "count": int(m.group(9))})
    return rows


def main():
    import renderdoc as rd
    emit("ORACLE_BEGIN file=%s sample=%s mutation=%s renderdoc=%s" % (rdc_path, sample_path, mutation,
                                                                       getattr(rd, "GetVersionString", lambda: "?")()))
    if mutation not in ("None", "ShiftX", "SwapHash"):
        emit("ORACLE_ERROR unknown_mutation %s" % mutation)
        return 2
    rows = parse_sample(sample_path)
    emit("ORACLE_SAMPLE rows=%d forward=%d" % (len(rows), len([r for r in rows if r["view"] == "forward"])))
    if not rows:
        emit("ORACLE_ERROR sample_empty")
        return 2
    cap = rd.OpenCaptureFile()
    result = cap.OpenFile(rdc_path, "", None)
    if not result_ok(result):
        emit("ORACLE_ERROR open_failed %s" % str(result))
        return 2
    emit("ORACLE_INFO driver=%s" % cap.DriverName())
    result, ctl = cap.OpenCapture(rd.ReplayOptions(), None)
    if not result_ok(result):
        emit("ORACLE_ERROR replay_open_failed %s" % str(result))
        return 3
    sf = ctl.GetStructuredFile()
    groups = []

    def find_groups(action):
        if action.children:
            if "GBufferFill" in action.GetName(sf):
                groups.append(action)
            for child in action.children:
                find_groups(child)

    for action in ctl.GetRootActions():
        find_groups(action)
    if len(groups) != 1:
        emit("ORACLE_ERROR gbufferfill_groups=%d" % len(groups))
        return 4
    draws = []

    def collect(action):
        if action.flags & rd.ActionFlags.Drawcall:
            draws.append(action)
        for child in action.children:
            collect(child)

    collect(groups[0])
    emit("ORACLE_GROUP name=%s draws=%d first_eid=%d last_eid=%d" % (groups[0].GetName(sf), len(draws), draws[0].eventId, draws[-1].eventId))
    draw_eids = set(d.eventId for d in draws)

    # ---- per-draw identity (same definition as compute_draw_hashes) ----
    buffer_cache = {}

    def buffer_sha(resource_id):
        key = str(resource_id)
        if key not in buffer_cache:
            data = ctl.GetBufferData(resource_id, 0, 0)
            buffer_cache[key] = (sha_hex(data), len(data))
        return buffer_cache[key]

    draw_info = {}
    hash_to_eids = {}
    for d in draws:
        ctl.SetFrameEvent(d.eventId, True)
        st = ctl.GetPipelineState()
        ib = st.GetIBuffer()
        vbs = st.GetVBuffers()
        vi = {v.name: v for v in st.GetVertexInputs()}
        for needed in ("POS", "UV", "TRANSFORM0"):
            if needed not in vi:
                emit("ORACLE_ERROR missing_input_element %s eid=%d" % (needed, d.eventId))
                return 5
        pos_vb = vbs[vi["POS"].vertexBuffer]
        uv_vb = vbs[vi["UV"].vertexBuffer]
        tr_vb = vbs[vi["TRANSFORM0"].vertexBuffer]
        if tr_vb.byteStride != 96 or vi["TRANSFORM0"].byteOffset != 0:
            emit("ORACLE_ERROR transform_layout stride=%d elem_off=%d eid=%d" % (tr_vb.byteStride, vi["TRANSFORM0"].byteOffset, d.eventId))
            return 5
        index_hex, _ = buffer_sha(ib.resourceId)
        pos_hex, _ = buffer_sha(pos_vb.resourceId)
        uv_hex, _ = buffer_sha(uv_vb.resourceId)
        tr_data = ctl.GetBufferData(tr_vb.resourceId, 0, 0)
        tr_off = tr_vb.byteOffset + d.instanceOffset * 96
        if tr_off + 48 > len(tr_data):
            emit("ORACLE_ERROR transform_range eid=%d off=%d size=%d" % (d.eventId, tr_off, len(tr_data)))
            return 5
        transform_hex = sha_hex(tr_data[tr_off:tr_off + 48])
        # materialID: the pixel shader's c_Material block (64 bytes: MaterialConstants, materialID = last int).
        refl = st.GetShaderReflection(rd.ShaderStage.Pixel)
        material = None
        material_block = -1
        for k, block in enumerate(refl.constantBlocks):
            if block.name == "c_Material":
                material_block = k
        if material_block < 0:
            emit("ORACLE_ERROR no_c_Material eid=%d" % d.eventId)
            return 5
        used = st.GetConstantBlock(rd.ShaderStage.Pixel, material_block, 0)
        cb = used.descriptor
        raw = ctl.GetBufferData(cb.resource, cb.byteOffset, 64)
        if len(raw) < 64:
            emit("ORACLE_ERROR material_cb_size eid=%d size=%d" % (d.eventId, len(raw)))
            return 5
        material = struct.unpack("<i", raw[60:64])[0]
        group_hash = fnv(FNV_BASIS, (index_hex + pos_hex + uv_hex).encode("ascii"))
        h = FNV_BASIS
        h = fnv(h, struct.pack("<I", material))
        h = fnv(h, struct.pack("<Q", group_hash))
        h = fnv(h, struct.pack("<3I", d.indexOffset, d.baseVertex & 0xFFFFFFFF, d.numIndices))
        h = fnv(h, transform_hex.encode("ascii"))
        folded = "%08X" % fold32(h)
        draw_info[d.eventId] = {"hash": folded, "material": material, "index_start": d.indexOffset, "vertex_start": d.baseVertex,
                                "index_count": d.numIndices, "first_instance": d.instanceOffset, "instances": d.numInstances}
        hash_to_eids.setdefault(folded, []).append(d.eventId)
        emit("ORACLE_DRAW eid=%d hash=%s material=%d index_start=%d vertex_start=%d index_count=%d first_instance=%d instances=%d" % (
            d.eventId, folded, material, d.indexOffset, d.baseVertex, d.numIndices, d.instanceOffset, d.numInstances))
    emit("ORACLE_DRAWS draws=%d distinct_hashes=%d distinct_buffers=%d" % (len(draws), len(hash_to_eids), len(buffer_cache)))

    # ---- targets of the pass ----
    ctl.SetFrameEvent(draws[-1].eventId, True)
    st = ctl.GetPipelineState()
    rt0 = st.GetOutputTargets()[0].resource
    depth = st.GetDepthTarget().resource
    tex = {t.resourceId: t for t in ctl.GetTextures()}
    width, height = tex[rt0].width, tex[rt0].height
    vp = st.GetViewport(0)
    emit("ORACLE_TARGETS rt0=%s depth=%s size=%dx%d fmt=%s viewport=%.1f,%.1f,%.1f,%.1f" % (
        rt0, depth, width, height, tex[rt0].format.Name(), vp.x, vp.y, vp.width, vp.height))

    # ---- comparison input (possibly mutated) ----
    work = [dict(r) for r in rows if r["view"] == "forward" and r["kind"] == "I" and r["count"] == 1]
    skipped = len(rows) - len(work)
    emit("ORACLE_INPUT comparable=%d skipped_non_forward_or_non_unique=%d" % (len(work), skipped))
    for r in work:
        r["qx"], r["qy"] = r["x"], r["y"]
    swapped = ""
    if mutation == "ShiftX":
        for r in work:
            r["qx"] = r["x"] + 1 if r["x"] + 1 < width else r["x"] - 1
    elif mutation == "SwapHash":
        first = work[0]
        other = next((r for r in work if r["hash"] != first["hash"]), None)
        if other is None:
            emit("ORACLE_ERROR swap_needs_two_distinct_hashes")
            return 6
        first["hash"], other["hash"] = other["hash"], first["hash"]
        swapped = " swapped_rows=(%d,%d)<->(%d,%d)" % (first["x"], first["y"], other["x"], other["y"])
    emit("ORACLE_MUTATION mode=%s%s" % (mutation, swapped))

    sub = rd.Subresource(0, 0, 0)

    def last_passing(resource, x, y):
        history = ctl.PixelHistory(resource, x, y, sub, rd.CompType.Typeless)
        best = None
        for m in history:
            if m.eventId in draw_eids and m.Passed():
                best = m
        return best

    compared = draw_mismatch = prim_mismatch = material_mismatch = unresolved = depth_disagree = 0
    mismatch_lines = ["# E1.7b identity oracle mismatches (mutation=%s%s)" % (mutation, swapped)]
    pixel_lines = ["# set x y qx qy | expected hash material primitive | got eid hash material primitive | depth_eid depth_prim | verdict"]
    for r in work:
        m = last_passing(rt0, r["qx"], r["qy"])
        md = last_passing(depth, r["qx"], r["qy"])
        d_eid = md.eventId if md else -1
        d_prim = md.primitiveID if md else -1
        if m is None:
            unresolved += 1
            pixel_lines.append("%s %d %d %d %d | %s %d %d | unresolved | %d %d | UNRESOLVED" % (
                r["set"], r["x"], r["y"], r["qx"], r["qy"], r["hash"], r["material"], r["primitive"], d_eid, d_prim))
            mismatch_lines.append("UNRESOLVED set=%s x=%d y=%d expected_hash=%s expected_prim=%d" % (r["set"], r["x"], r["y"], r["hash"], r["primitive"]))
            continue
        compared += 1
        info = draw_info[m.eventId]
        verdict = "OK"
        if info["hash"] != r["hash"]:
            draw_mismatch += 1
            verdict = "DRAW_MISMATCH"
            mismatch_lines.append("DRAW_MISMATCH set=%s x=%d y=%d query=(%d,%d) expected_hash=%s got_hash=%s got_eid=%d expected_material=%d got_material=%d" % (
                r["set"], r["x"], r["y"], r["qx"], r["qy"], r["hash"], info["hash"], m.eventId, r["material"], info["material"]))
        if m.primitiveID != r["primitive"]:
            prim_mismatch += 1
            verdict += "+PRIM_MISMATCH" if verdict != "OK" else ""
            if verdict == "OK":
                verdict = "PRIM_MISMATCH"
            mismatch_lines.append("PRIM_MISMATCH set=%s x=%d y=%d query=(%d,%d) hash=%s expected_prim=%d got_prim=%d got_eid=%d" % (
                r["set"], r["x"], r["y"], r["qx"], r["qy"], info["hash"], r["primitive"], m.primitiveID, m.eventId))
        if info["material"] != r["material"]:
            material_mismatch += 1
        if d_eid != m.eventId or d_prim != m.primitiveID:
            depth_disagree += 1
        pixel_lines.append("%s %d %d %d %d | %s %d %d | %d %s %d %d | %d %d | %s" % (
            r["set"], r["x"], r["y"], r["qx"], r["qy"], r["hash"], r["material"], r["primitive"], m.eventId, info["hash"],
            info["material"], m.primitiveID, d_eid, d_prim, verdict))
    write_file(pixels_out, pixel_lines)
    write_file(mismatch_out, mismatch_lines)
    sets = {}
    for r in work:
        sets[r["set"]] = sets.get(r["set"], 0) + 1
    emit("ORACLE_SETS " + " ".join("%s=%d" % (k, sets[k]) for k in sorted(sets)))
    emit("IDENTITY_ORACLE compared=%d draw_mismatches=%d prim_mismatches=%d unresolved=%d material_mismatches=%d "
         "depth_vs_color_disagree=%d mutation=%s width=%d height=%d" % (
             compared, draw_mismatch, prim_mismatch, unresolved, material_mismatch, depth_disagree, mutation, width, height))
    ctl.Shutdown()
    cap.Shutdown()
    return 0


code = 1
try:
    code = main()
except Exception:
    emit("ORACLE_ERROR exception %s" % traceback.format_exc().replace("\n", " | "))
    code = 9
emit("ORACLE_DONE code=%d" % code)
flush_and_exit(0)
