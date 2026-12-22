/* =========================================================================
 *  UAV Data Intelligence Platform — 无人机航拍 3D 分布与相机视锥体查看器
 *
 *  基于 CesiumJS 的纯前端三维可视化引擎：
 *    - 4.6 万+ 照片按 GPS 分布渲染为带姿态的相机视锥体（frustum）
 *    - 600+ 视频 SRT 遥测轨迹回放（机位/航向/俯仰随时间插值）
 *    - 190 架次筛选、按类型/高度/RTK/姿态着色、硬盘占用评估
 *
 *  数据来源：data\ 目录下由 extract_telemetry.ps1 提取的紧凑 JSON
 *  （全部相对路径加载，克隆到任意机器即可运行）；
 *  缩略图/原图按需从本地 server.ps1 获取（/api/thumb、/api/full），
 *  无媒体数据时仅缩略图不可用，其余功能不受影响。
 * ========================================================================= */

(function () {
  "use strict";

  // Cesium setup (zero token required for Esri / Carto / OSM / offline grid)
  if (typeof Cesium === "undefined") {
    document.getElementById("loadingText").innerHTML =
      "未能加载 Cesium 引擎（vendor/cesium 目录缺失或损坏）。<br/>请确认平台文件夹完整：Cesium 已随仓库本地化分发，无需联网。";
    return;
  }

  // Cesium is served same-origin from vendor/cesium/; Workers/Assets paths
  // are auto-detected from the script URL, so no CESIUM_BASE_URL override.
  Cesium.Ion.defaultAccessToken = "";

  const viewer = new Cesium.Viewer("cesiumContainer", {
    animation: false,
    baseLayerPicker: false,
    fullscreenButton: false,
    geocoder: false,
    homeButton: false,
    infoBox: false,
    sceneModePicker: false,
    selectionIndicator: false,
    timeline: false,
    navigationHelpButton: false,
    shadows: false,
    shouldAnimate: false,
    requestRenderMode: false,
    baseLayer: false,
    globe: new Cesium.Globe(Cesium.Ellipsoid.WGS84),
  });

  viewer.scene.globe.depthTestAgainstTerrain = false;
  viewer.scene.globe.enableLighting = false;
  viewer.scene.globe.baseColor = Cesium.Color.fromCssColorString("#0b1526");
  viewer.scene.backgroundColor = Cesium.Color.fromCssColorString("#050a12");
  viewer.scene.highDynamicRange = false;

  // Basemap switcher
  let currentBaseLayer = null;
  function setBasemap(kind) {
    if (currentBaseLayer) {
      viewer.imageryLayers.remove(currentBaseLayer, true);
      currentBaseLayer = null;
    }
    if (kind === "offline") {
      currentBaseLayer = viewer.imageryLayers.addImageryProvider(
        new Cesium.GridImageryProvider({
          cells: 8,
          color: Cesium.Color.fromCssColorString("#38bdf8").withAlpha(0.28),
          glowColor: Cesium.Color.fromCssColorString("#0ea5e9").withAlpha(0.18),
          glowWidth: 2,
          backgroundColor: Cesium.Color.fromCssColorString("#0a1424"),
        })
      );
      return;
    }
    let url = "";
    let opts = { maximumLevel: 19 };
    if (kind === "esri") {
      url = "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}";
      opts.credit = "Esri World Imagery (WGS-84)";
    } else if (kind === "carto_dark") {
      url = "https://basemaps.cartocdn.com/dark_all/{z}/{x}/{y}@2x.png";
      opts.credit = "CartoDB Dark Matter";
    } else if (kind === "osm") {
      url = "https://tile.openstreetmap.org/{z}/{x}/{y}.png";
      opts.credit = "OpenStreetMap";
    }
    const provider = new Cesium.UrlTemplateImageryProvider({ url, ...opts });
    currentBaseLayer = viewer.imageryLayers.addImageryProvider(provider);
  }
  setBasemap("esri");

  // Application state
  let SUMMARY = null;
  let FLIGHTS = [];
  let FLIGHT_MAP = new Map();
  let FLIGHT_GROUND = new Map(); // takeoff/ground elevation per flight (median absAlt - relAlt)
  let PHOTOS = [];               // unpacked objects
  let FILTERED = [];             // currently visible photo indices
  let VIDEOS = [];
  let SELECTED_FLIGHT = null;    // null = all flights
  let SELECTED_PHOTO_IDX = -1;   // index into PHOTOS

  // Cesium collections / primitives
  const pointCollection = viewer.scene.primitives.add(new Cesium.PointPrimitiveCollection());
  let pointMap = new Map();      // Cesium PointPrimitive -> photo idx
  let frustumLinePrim = null;
  let frustumFacePrim = null;
  let dropLinePrim = null;
  let videoPrim = null;
  let highlightEntities = [];
  let currentFrustumCount = 0;

  // Color palette helpers
  const C = {
    m4t: Cesium.Color.fromCssColorString("#38bdf8"),
    m3m: Cesium.Color.fromCssColorString("#34d399"),
    ms:  Cesium.Color.fromCssColorString("#a78bfa"),
    oth: Cesium.Color.fromCssColorString("#f472b6"),
    rtk50: Cesium.Color.fromCssColorString("#22c55e"),
    rtkFloat: Cesium.Color.fromCssColorString("#fbbf24"),
    rtkNone: Cesium.Color.fromCssColorString("#fb7185"),
    nadir: Cesium.Color.fromCssColorString("#38bdf8"),
    oblique: Cesium.Color.fromCssColorString("#f59e0b"),
    video: Cesium.Color.fromCssColorString("#22d3ee").withAlpha(0.5),
    selected: Cesium.Color.fromCssColorString("#fde047"),
    lrfBeam: Cesium.Color.fromCssColorString("#fb7185"),
  };

  function getAltColor(relAlt) {
    const t = Math.max(0, Math.min(1, relAlt / 150));
    if (t < 0.33) return Cesium.Color.lerp(Cesium.Color.fromCssColorString("#22c55e"), Cesium.Color.fromCssColorString("#06b6d4"), t / 0.33, new Cesium.Color());
    if (t < 0.66) return Cesium.Color.lerp(Cesium.Color.fromCssColorString("#06b6d4"), Cesium.Color.fromCssColorString("#fbbf24"), (t - 0.33) / 0.33, new Cesium.Color());
    return Cesium.Color.lerp(Cesium.Color.fromCssColorString("#fbbf24"), Cesium.Color.fromCssColorString("#f43f5e"), (t - 0.66) / 0.34, new Cesium.Color());
  }

  function getPhotoColor(p) {
    const mode = document.getElementById("colorModeSel").value;
    if (mode === "kind") {
      if (p.kind === "rgb_m4t") return C.m4t;
      if (p.kind === "rgb_m3m") return C.m3m;
      if (p.kind === "ms_station") return C.ms;
      return C.oth;
    }
    if (mode === "alt") return getAltColor(p.relAlt);
    if (mode === "rtk") {
      if (p.rtkFlag === 50) return C.rtk50;
      if (p.rtkFlag === 34) return C.rtkFloat;
      return C.rtkNone;
    }
    if (mode === "pitch") {
      return p.gPitch > -75 ? C.oblique : C.nadir;
    }
    return C.m4t;
  }

  function updateLegend() {
    const mode = document.getElementById("colorModeSel").value;
    const el = document.getElementById("colorLegend");
    let items = [];
    if (mode === "kind") {
      items = [
        ["#38bdf8", "M4T 可见光"],
        ["#34d399", "M3M 可见光"],
        ["#a78bfa", "M3M 多光谱站(4波段)"],
      ];
    } else if (mode === "alt") {
      items = [
        ["#22c55e", "低空 <50m"],
        ["#06b6d4", "50–100m"],
        ["#fbbf24", "100–130m"],
        ["#f43f5e", ">130m"],
      ];
    } else if (mode === "rtk") {
      items = [
        ["#22c55e", "RTK 固定解 (50)"],
        ["#fbbf24", "RTK 浮点解 (34)"],
        ["#fb7185", "单点/无 RTK"],
      ];
    } else {
      items = [
        ["#38bdf8", "正射 (≤ -75°)"],
        ["#f59e0b", "倾斜 (> -75°)"],
      ];
    }
    el.innerHTML = items.map(([c, label]) =>
      `<span class="legend-item"><span class="swatch" style="background:${c}"></span>${label}</span>`
    ).join("");
  }

  // Elevation resolver
  function getDisplayAlt(p) {
    const mode = document.getElementById("altModeSel").value;
    if (mode === "abs") return p.absAlt;
    if (mode === "rel_flat") return Math.max(2, p.relAlt);
    // rel_local: preserve mountain relief within same flight relative to takeoff plane
    const gnd = FLIGHT_GROUND.get(p.flight) || 0;
    return Math.max(3, p.absAlt - gnd);
  }

  function getDisplayAltFromTrack(flight, absAlt, relAlt) {
    const mode = document.getElementById("altModeSel").value;
    if (mode === "abs") return absAlt;
    if (mode === "rel_flat") return Math.max(2, relAlt);
    const gnd = FLIGHT_GROUND.get(flight);
    if (gnd !== undefined) return Math.max(3, absAlt - gnd);
    return Math.max(2, relAlt);
  }

  // Estimate horizontal FOV (radians) & aspect ratio from real intrinsics or DJI defaults
  function getCameraFovAndAspect(p) {
    let aspect = 4 / 3;
    if (p.imgW > 0 && p.imgH > 0) aspect = p.imgW / p.imgH;
    let hfov = 73.7 * Math.PI / 180; // default 24mm eq. wide camera
    if (p.calFocalPx && p.calFocalPx > 100 && p.imgW > 0) {
      hfov = 2 * Math.atan(p.imgW / (2 * p.calFocalPx));
      // clamp sanity
      hfov = Math.max(12 * Math.PI / 180, Math.min(105 * Math.PI / 180, hfov));
    } else if (p.kind === "ms_station") {
      hfov = 61.2 * Math.PI / 180; // M3M multispectral 25mm eq.
    } else if (p.src && p.src.indexOf("Zoom") >= 0) {
      hfov = 15 * Math.PI / 180;
    } else if (p.src && p.src.indexOf("IR") >= 0) {
      hfov = 45 * Math.PI / 180;
    }
    return { hfov, aspect };
  }

  // Exact DJI Gimbal Euler (yaw CW from N, pitch -90 down, roll) -> local ENU basis
  function computeFrustumCornersECEF(p, depthOverride) {
    const alt = getDisplayAlt(p);
    const apex = Cesium.Cartesian3.fromDegrees(p.lon, p.lat, alt);
    const enuToFixed = Cesium.Transforms.eastNorthUpToFixedFrame(apex);

    const deg = Math.PI / 180;
    const y = (p.gYaw || 0) * deg;
    const pitch = (p.gPitch !== undefined ? p.gPitch : -90) * deg;
    const r = (p.gRoll || 0) * deg;

    const cp = Math.cos(pitch), sp = Math.sin(pitch);
    const cy = Math.cos(y), sy = Math.sin(y);

    // forward, right0, up0 in local ENU (X=East, Y=North, Z=Up)
    const fx = cp * sy, fy = cp * cy, fz = sp;
    const r0x = cy, r0y = -sy, r0z = 0;
    const u0x = -sp * sy, u0y = -sp * cy, u0z = cp;

    // Apply roll around forward axis
    const cr = Math.cos(r), sr = Math.sin(r);
    const rx = r0x * cr + u0x * sr;
    const ry = r0y * cr + u0y * sr;
    const rz = r0z * cr + u0z * sr;
    const ux = -r0x * sr + u0x * cr;
    const uy = -r0y * sr + u0y * cr;
    const uz = -r0z * sr + u0z * cr;

    // Frustum depth
    const lenMode = document.getElementById("frustumLenMode").value;
    const sliderVal = parseFloat(document.getElementById("rngFrustumScale").value) || 30;
    let depth = sliderVal;
    if (depthOverride !== undefined) {
      depth = depthOverride;
    } else if (lenMode === "lrf") {
      if (p.lrfDist && p.lrfDist > 5 && p.lrfDist < 600) {
        depth = p.lrfDist;
      } else {
        const downSin = Math.max(0.22, -sp);
        depth = Math.max(12, Math.min(260, Math.max(10, p.relAlt) / downSin));
      }
      // allow gentle scaling via slider (30 = 1.0x)
      depth = depth * (sliderVal / 30);
    }
    depth = Math.max(8, Math.min(400, depth));

    const { hfov, aspect } = getCameraFovAndAspect(p);
    const halfW = depth * Math.tan(hfov / 2);
    const halfH = halfW / aspect;

    function toWorld(lx, ly, lz) {
      return Cesium.Matrix4.multiplyByPoint(
        enuToFixed,
        new Cesium.Cartesian3(lx, ly, lz),
        new Cesium.Cartesian3()
      );
    }

    const cx = fx * depth, cy0 = fy * depth, cz = fz * depth;
    const tl = toWorld(cx - halfW * rx + halfH * ux, cy0 - halfW * ry + halfH * uy, cz - halfW * rz + halfH * uz);
    const tr = toWorld(cx + halfW * rx + halfH * ux, cy0 + halfW * ry + halfH * uy, cz + halfW * rz + halfH * uz);
    const br = toWorld(cx + halfW * rx - halfH * ux, cy0 + halfW * ry - halfH * uy, cz + halfW * rz - halfH * uz);
    const bl = toWorld(cx - halfW * rx - halfH * ux, cy0 - halfW * ry - halfH * uy, cz - halfW * rz - halfH * uz);
    const topMid = toWorld(cx + halfH * 1.18 * ux, cy0 + halfH * 1.18 * uy, cz + halfH * 1.18 * uz);
    const baseMid = toWorld(cx + halfH * ux, cy0 + halfH * uy, cz + halfH * uz);

    return { apex, tl, tr, br, bl, topMid, baseMid, depth, halfW, halfH, hfov, aspect };
  }

  function removePrim(p) {
    if (p) { viewer.scene.primitives.remove(p); }
    return null;
  }

  function photoPassesFilter(p) {
    if (SELECTED_FLIGHT && p.flight !== SELECTED_FLIGHT) return false;
    const kf = document.getElementById("kindFilter").value;
    if (kf !== "all" && p.kind !== kf) return false;
    const pf = document.getElementById("pitchFilter").value;
    if (pf === "nadir" && p.gPitch > -75) return false;
    if (pf === "oblique" && p.gPitch <= -75) return false;
    if (document.getElementById("chkRtkOnly").checked && p.rtkFlag !== 50) return false;
    return true;
  }

  function rebuildPoints() {
    pointCollection.removeAll();
    pointMap.clear();
    FILTERED = [];
    const showPts = document.getElementById("chkPoints").checked;
    const ptSize = parseInt(document.getElementById("rngPtSize").value, 10) || 4;

    for (let i = 0; i < PHOTOS.length; i++) {
      const p = PHOTOS[i];
      if (!photoPassesFilter(p)) continue;
      FILTERED.push(i);
      if (!showPts) continue;
      const alt = getDisplayAlt(p);
      const col = getPhotoColor(p);
      const pt = pointCollection.add({
        position: Cesium.Cartesian3.fromDegrees(p.lon, p.lat, alt),
        color: col,
        pixelSize: i === SELECTED_PHOTO_IDX ? ptSize + 6 : ptSize,
        outlineColor: i === SELECTED_PHOTO_IDX ? C.selected : Cesium.Color.BLACK.withAlpha(0.5),
        outlineWidth: i === SELECTED_PHOTO_IDX ? 2 : 0.6,
      });
      pointMap.set(pt, i);
    }

    // Drop lines if toggled (only when filtered subset <= 2500 to keep crisp)
    dropLinePrim = removePrim(dropLinePrim);
    if (document.getElementById("chkDropLines").checked && FILTERED.length > 0 && FILTERED.length <= 2500) {
      const instances = [];
      for (const idx of FILTERED) {
        const p = PHOTOS[idx];
        const alt = getDisplayAlt(p);
        instances.push(
          new Cesium.GeometryInstance({
            geometry: new Cesium.SimplePolylineGeometry({
              positions: [
                Cesium.Cartesian3.fromDegrees(p.lon, p.lat, alt),
                Cesium.Cartesian3.fromDegrees(p.lon, p.lat, 0),
              ],
            }),
            attributes: {
              color: Cesium.ColorGeometryInstanceAttribute.fromColor(
                Cesium.Color.WHITE.withAlpha(0.22)
              ),
            },
          })
        );
      }
      if (instances.length > 0) {
        dropLinePrim = viewer.scene.primitives.add(
          new Cesium.Primitive({
            geometryInstances: instances,
            appearance: new Cesium.PerInstanceColorAppearance({ flat: true, translucent: true }),
            asynchronous: false,
          })
        );
      }
    }
  }

  function rebuildVideoTracks() {
    videoPrim = removePrim(videoPrim);
    if (!document.getElementById("chkVideos").checked) return;
    const instances = [];
    for (const vt of VIDEOS) {
      if (SELECTED_FLIGHT && vt.flight !== SELECTED_FLIGHT) continue;
      if (vt.pts.length < 2) continue;
      const positions = [];
      for (const pt of vt.pts) {
        positions.push(Cesium.Cartesian3.fromDegrees(pt[0], pt[1], getDisplayAltFromTrack(vt.flight, pt[2], pt[3])));
      }
      instances.push(
        new Cesium.GeometryInstance({
          geometry: new Cesium.PolylineGeometry({ positions, width: 1.8 }),
          attributes: {
            color: Cesium.ColorGeometryInstanceAttribute.fromColor(C.video),
          },
        })
      );
    }
    if (instances.length > 0) {
      videoPrim = viewer.scene.primitives.add(
        new Cesium.Primitive({
          geometryInstances: instances,
          appearance: new Cesium.PolylineColorAppearance({ translucent: true }),
          asynchronous: false,
        })
      );
    }
  }

  function pickFrustumCandidates(useViewport) {
    const maxF = parseInt(document.getElementById("rngMaxFrustums").value, 10) || 1200;
    let pool = FILTERED;
    if (useViewport && !SELECTED_FLIGHT) {
      const rect = viewer.camera.computeViewRectangle(viewer.scene.globe.ellipsoid);
      if (rect) {
        const w = Cesium.Math.toDegrees(rect.west);
        const e = Cesium.Math.toDegrees(rect.east);
        const s = Cesium.Math.toDegrees(rect.south);
        const n = Cesium.Math.toDegrees(rect.north);
        const inView = [];
        for (const idx of FILTERED) {
          const p = PHOTOS[idx];
          if (p.lon >= w && p.lon <= e && p.lat >= s && p.lat <= n) inView.push(idx);
        }
        if (inView.length > 0) pool = inView;
      }
    }
    if (pool.length <= maxF) return pool;
    // Uniform stride sampling across pool
    const step = pool.length / maxF;
    const out = [];
    for (let k = 0; k < maxF; k++) out.push(pool[Math.floor(k * step)]);
    return out;
  }

  function rebuildFrustums(useViewport = true) {
    frustumLinePrim = removePrim(frustumLinePrim);
    frustumFacePrim = removePrim(frustumFacePrim);
    currentFrustumCount = 0;

    if (!document.getElementById("chkFrustums").checked || FILTERED.length === 0) {
      document.getElementById("kpiFrustums").textContent = "0";
      return;
    }

    const indices = pickFrustumCandidates(useViewport);
    const alpha = parseFloat(document.getElementById("rngAlpha").value);
    const lineInstances = [];
    const faceInstances = [];

    for (const idx of indices) {
      const p = PHOTOS[idx];
      const f = computeFrustumCornersECEF(p);
      const col = getPhotoColor(p);
      const lineCol = col.withAlpha(0.72);
      const faceCol = col.withAlpha(alpha);

      // 4 pyramid rays + 4 image base rectangle edges + top-edge heading tick
      const segs = [
        [f.apex, f.tl], [f.apex, f.tr], [f.apex, f.br], [f.apex, f.bl],
        [f.tl, f.tr, f.br, f.bl, f.tl],
        [f.baseMid, f.topMid],
      ];
      for (const s of segs) {
        lineInstances.push(
          new Cesium.GeometryInstance({
            id: idx,
            geometry: new Cesium.SimplePolylineGeometry({ positions: s }),
            attributes: {
              color: Cesium.ColorGeometryInstanceAttribute.fromColor(lineCol),
            },
          })
        );
      }

      if (alpha > 0.005) {
        // Base image plane quad (two triangles)
        const pos = new Float64Array([
          f.tl.x, f.tl.y, f.tl.z,
          f.tr.x, f.tr.y, f.tr.z,
          f.br.x, f.br.y, f.br.z,
          f.bl.x, f.bl.y, f.bl.z,
        ]);
        const idxArr = new Uint16Array([0, 1, 2, 0, 2, 3]);
        const geom = new Cesium.Geometry({
          attributes: {
            position: new Cesium.GeometryAttribute({
              componentDatatype: Cesium.ComponentDatatype.DOUBLE,
              componentsPerAttribute: 3,
              values: pos,
            }),
          },
          indices: idxArr,
          primitiveType: Cesium.PrimitiveType.TRIANGLES,
          boundingSphere: Cesium.BoundingSphere.fromVertices(pos),
        });
        faceInstances.push(
          new Cesium.GeometryInstance({
            id: idx,
            geometry: geom,
            attributes: {
              color: Cesium.ColorGeometryInstanceAttribute.fromColor(faceCol),
            },
          })
        );
      }
    }

    if (lineInstances.length > 0) {
      frustumLinePrim = viewer.scene.primitives.add(
        new Cesium.Primitive({
          geometryInstances: lineInstances,
          appearance: new Cesium.PerInstanceColorAppearance({ flat: true, translucent: true }),
          asynchronous: false,
        })
      );
    }
    if (faceInstances.length > 0) {
      frustumFacePrim = viewer.scene.primitives.add(
        new Cesium.Primitive({
          geometryInstances: faceInstances,
          appearance: new Cesium.PerInstanceColorAppearance({
            flat: true,
            translucent: true,
            closed: false,
          }),
          asynchronous: false,
        })
      );
    }

    currentFrustumCount = indices.length;
    document.getElementById("kpiFrustums").textContent = currentFrustumCount.toLocaleString();
    const note = indices.length < FILTERED.length
      ? `（抽样显示 ${indices.length}/${FILTERED.length} 个视锥体，选择单架次或点击“刷新视野视锥体”可看全量）`
      : `（已完整渲染全部 ${indices.length} 个视锥体）`;
    document.getElementById("statusPill").textContent =
      `左键点击照片点或视锥体查看本地原图 · ${note}`;
  }

  function clearHighlights() {
    for (const e of highlightEntities) viewer.entities.remove(e);
    highlightEntities = [];
  }

  function formatBytes(b) {
    if (b >= 1e12) return (b / (1024 ** 4)).toFixed(2) + " TB";
    if (b >= 1e9) return (b / (1024 ** 3)).toFixed(2) + " GB";
    if (b >= 1e6) return (b / (1024 ** 2)).toFixed(1) + " MB";
    return (b / 1024).toFixed(0) + " KB";
  }

  function selectPhoto(idx, flyTo = false) {
    if (idx < 0 || idx >= PHOTOS.length) return;
    SELECTED_PHOTO_IDX = idx;
    const p = PHOTOS[idx];
    clearHighlights();

    const f = computeFrustumCornersECEF(p);
    // Highlight selected frustum in bright gold
    const edgeList = [
      [f.apex, f.tl], [f.apex, f.tr], [f.apex, f.br], [f.apex, f.bl],
      [f.tl, f.tr, f.br, f.bl, f.tl],
      [f.baseMid, f.topMid],
    ];
    for (const seg of edgeList) {
      highlightEntities.push(viewer.entities.add({
        polyline: { positions: seg, width: 3.0, material: C.selected },
      }));
    }
    highlightEntities.push(viewer.entities.add({
      polygon: {
        hierarchy: [f.tl, f.tr, f.br, f.bl],
        perPositionHeight: true,
        material: C.selected.withAlpha(0.22),
      },
    }));

    // Draw DJI M4T Laser Rangefinder beam if valid
    if (p.lrfDist && p.lrfDist > 2 && p.lrfLat && p.lrfLon) {
      const targetAlt = document.getElementById("altModeSel").value === "abs"
        ? (p.lrfAbsAlt || 0)
        : Math.max(0, (p.lrfAbsAlt || 0) - (FLIGHT_GROUND.get(p.flight) || 0));
      const lrfPt = Cesium.Cartesian3.fromDegrees(p.lrfLon, p.lrfLat, targetAlt);
      highlightEntities.push(viewer.entities.add({
        polyline: {
          positions: [f.apex, lrfPt],
          width: 2.5,
          material: new Cesium.PolylineDashMaterialProperty({ color: C.lrfBeam, dashLength: 10 }),
        },
      }));
      highlightEntities.push(viewer.entities.add({
        position: lrfPt,
        point: { pixelSize: 9, color: C.lrfBeam, outlineColor: Cesium.Color.WHITE, outlineWidth: 1.5 },
        label: {
          text: `LRF ${p.lrfDist.toFixed(1)}m`,
          font: "12px monospace",
          fillColor: Cesium.Color.WHITE,
          showBackground: true,
          backgroundColor: Cesium.Color.fromCssColorString("rgba(15,23,42,0.85)"),
          pixelOffset: new Cesium.Cartesian2(0, -16),
        },
      }));
    }

    // Open inspector drawer & load thumbnail live from local server
    document.getElementById("inspector").classList.add("open");
    document.getElementById("inspTitle").textContent = p.name;
    document.getElementById("inspBadge").textContent =
      p.kind === "ms_station" ? `多光谱 ${p.msBands}波段` : `${p.model} · ${p.src || "RGB"}`;

    const thumbLoading = document.getElementById("thumbLoading");
    const inspImg = document.getElementById("inspImg");
    thumbLoading.style.display = "flex";
    thumbLoading.textContent = "正在从本地磁盘读取并生成缩略图...";
    const enc = encodeURIComponent(p.relPath);
    inspImg.onload = () => { thumbLoading.style.display = "none"; };
    inspImg.onerror = () => { thumbLoading.textContent = "缩略图加载失败（确认 server.ps1 运行中）"; };
    inspImg.src = `/api/thumb?path=${enc}&w=640`;
    inspImg.dataset.fullUrl = `/api/full?path=${enc}`;

    // Footprint & GSD estimate
    const footW = (2 * f.halfW).toFixed(1);
    const footH = (2 * f.halfH).toFixed(1);
    const gsd = p.imgW > 0 ? ((2 * f.halfW * 100) / p.imgW).toFixed(2) : "-";
    const rtkTxt = p.rtkFlag === 50
      ? `固定解 50 (H:${(p.rtkStdH * 100).toFixed(2)}cm)`
      : (p.rtkFlag === 34 ? "浮点解 34" : "单点/无 RTK");

    const cells = [
      ["所属架次", p.flight, true],
      ["拍摄时间", p.ts || "-", true],
      ["经度 (WGS-84)", p.lon.toFixed(7)],
      ["纬度 (WGS-84)", p.lat.toFixed(7)],
      ["绝对海拔 / 相对高", `${p.absAlt.toFixed(1)}m / ${p.relAlt.toFixed(1)}m`],
      ["云台姿态 Y/P/R", `${p.gYaw}° / ${p.gPitch}° / ${p.gRoll}°`],
      ["RTK 状态/精度", rtkTxt],
      ["激光测距 LRF", p.lrfDist ? `${p.lrfDist.toFixed(2)} m` : "无"],
      ["水平视场角 HFOV", `${(f.hfov * 180 / Math.PI).toFixed(1)}°`],
      ["地面覆盖 / GSD", `${footW}×${footH}m (${gsd} cm/px)`],
      ["分辨率 / 大小", `${p.imgW}×${p.imgH} · ${formatBytes(p.size)}`],
      ["标定焦距(px)", p.calFocalPx ? p.calFocalPx.toFixed(1) : "等效默认"],
      ["相对路径", p.relPath, true],
    ];
    document.getElementById("inspMeta").innerHTML = cells.map(([k, v, wide]) =>
      `<div class="meta-cell ${wide ? "wide" : ""}"><div class="k">${k}</div><div class="v">${v}</div></div>`
    ).join("");

    if (flyTo) {
      viewer.camera.flyTo({
        destination: Cesium.Cartesian3.fromDegrees(p.lon, p.lat, getDisplayAlt(p) + Math.max(80, f.depth * 2.1)),
        orientation: { heading: Cesium.Math.toRadians(p.gYaw || 0), pitch: Cesium.Math.toRadians(-55), roll: 0 },
        duration: 0.9,
      });
    }
  }

  // Click handler for points & frustums
  const handler = new Cesium.ScreenSpaceEventHandler(viewer.scene.canvas);
  handler.setInputAction((movement) => {
    const picked = viewer.scene.pick(movement.position);
    if (!Cesium.defined(picked)) return;
    if (pointMap.has(picked.primitive)) {
      selectPhoto(pointMap.get(picked.primitive), false);
    } else if (typeof picked.id === "number" && picked.id >= 0 && picked.id < PHOTOS.length) {
      selectPhoto(picked.id, false);
    }
  }, Cesium.ScreenSpaceEventType.LEFT_CLICK);

  // Region clustering for quick jump
  function inferRegionName(lat, lon) {
    if (Math.abs(lat - 26.1) < 1.5 && Math.abs(lon - 106.1) < 1.5) return "贵州安顺 / 紫云";
    if (Math.abs(lat - 30.15) < 1.0 && Math.abs(lon - 120.15) < 1.0) return "浙江杭州";
    if (Math.abs(lat - 31.1) < 1.0 && Math.abs(lon - 104.4) < 1.0) return "四川德阳 / 成都北";
    if (Math.abs(lat - 31.4) < 1.0 && Math.abs(lon - 119.95) < 1.0) return "江苏宜兴 / 太湖西";
    return `${lat.toFixed(1)}°N, ${lon.toFixed(1)}°E`;
  }

  function renderRegions() {
    const groups = new Map();
    for (const f of FLIGHTS) {
      const key = `${Math.round(f.cLat)},${Math.round(f.cLon)}`;
      if (!groups.has(key)) groups.set(key, { flights: [], photos: 0 });
      const g = groups.get(key);
      g.flights.push(f);
      g.photos += f.count;
    }
    const sorted = Array.from(groups.values()).sort((a, b) => b.photos - a.photos);
    const grid = document.getElementById("regionGrid");
    grid.innerHTML = "";
    for (const g of sorted) {
      const cLat = g.flights.reduce((s, x) => s + x.cLat, 0) / g.flights.length;
      const cLon = g.flights.reduce((s, x) => s + x.cLon, 0) / g.flights.length;
      const minLat = Math.min(...g.flights.map(x => x.minLat));
      const maxLat = Math.max(...g.flights.map(x => x.maxLat));
      const minLon = Math.min(...g.flights.map(x => x.minLon));
      const maxLon = Math.max(...g.flights.map(x => x.maxLon));
      const card = document.createElement("div");
      card.className = "region-card";
      card.innerHTML = `<div class="r-name">${inferRegionName(cLat, cLon)}</div>
        <div class="r-meta">${g.flights.length}架次 · ${g.photos.toLocaleString()}张</div>`;
      card.onclick = () => {
        const pad = 0.04;
        viewer.camera.flyTo({
          destination: Cesium.Rectangle.fromDegrees(minLon - pad, minLat - pad, maxLon + pad, maxLat + pad),
          duration: 1.2,
        });
        setTimeout(() => rebuildFrustums(true), 1300);
      };
      grid.appendChild(card);
    }
  }

  function renderFlightList(filterText = "") {
    const q = filterText.trim().toLowerCase();
    const listEl = document.getElementById("flightList");
    listEl.innerHTML = "";
    const shown = FLIGHTS.filter(f => !q || f.flight.toLowerCase().includes(q) || f.models.toLowerCase().includes(q));
    for (const f of shown) {
      const div = document.createElement("div");
      div.className = "flight-item" + (SELECTED_FLIGHT === f.flight ? " selected" : "");
      div.innerHTML = `
        <div class="flight-name">${f.flight}</div>
        <div class="flight-meta">
          <span>${f.count}张</span>
          <span>${formatBytes(f.bytes)}</span>
          ${f.m4t ? `<span class="badge m4t">M4T:${f.m4t}</span>` : ""}
          ${f.m3m ? `<span class="badge m3m">M3M:${f.m3m}</span>` : ""}
          ${f.ms ? `<span class="badge ms">MS:${f.ms}</span>` : ""}
          ${f.rtk ? `<span class="badge rtk">RTK:${f.rtk}</span>` : ""}
          ${f.oblique ? `<span class="badge obl">倾斜:${f.oblique}</span>` : ""}
        </div>`;
      div.onclick = () => {
        SELECTED_FLIGHT = f.flight;
        renderFlightList(document.getElementById("flightSearch").value);
        rebuildPoints();
        rebuildVideoTracks();
        rebuildFrustums(false);
        const pad = 0.0025;
        viewer.camera.flyTo({
          destination: Cesium.Rectangle.fromDegrees(f.minLon - pad, f.minLat - pad, f.maxLon + pad, f.maxLat + pad),
          duration: 1.0,
        });
      };
      listEl.appendChild(div);
    }
  }

  function renderStorageTab() {
    if (!SUMMARY) return;
    const rawTB = SUMMARY.totalBytes / (1024 ** 4);
    const scale30 = 30 / rawTB;
    const nJpg = (SUMMARY.extensions[".JPG"]?.count || 0);
    const nMsStation = SUMMARY.kinds["ms_station"] || 0;
    const totalStations = nJpg + nMsStation;
    const avgThumbMB = 0.045; // 45KB 512~640px WebP/JPG thumb
    const thumbGB = (totalStations * avgThumbMB) / 1024;
    const metaMB = 14.43; // measured exact!

    const extRows = Object.entries(SUMMARY.extensions).slice(0, 8).map(([ext, st]) =>
      `<tr><td>${ext}</td><td>${st.count.toLocaleString()}</td><td>${formatBytes(st.bytes)}</td></tr>`
    ).join("");

    document.getElementById("storageContent").innerHTML = `
      <div class="stor-card">
        <h4><span>当前目录实测 (C:\\Data\\20261130)</span><span style="color:#38bdf8">${formatBytes(SUMMARY.totalBytes)}</span></h4>
        <p>共 <b>${SUMMARY.totalFiles.toLocaleString()}</b> 个文件 · ${SUMMARY.geoPhotos.toLocaleString()} 个地理站点 (100% 含坐标) · ${SUMMARY.videoTracks} 条 SRT 视频轨迹</p>
        <table class="ext-table" style="margin-top:6px;">
          <thead><tr><th>后缀</th><th>数量</th><th>体积</th></tr></thead>
          <tbody>${extRows}</tbody>
        </table>
      </div>

      <div class="stor-card">
        <h4><span>方案 A · 极简纯索引 (当前已落地)</span><span style="color:#34d399">~15 MB</span></h4>
        <p>仅存储 JSON 遥测索引，预览图由本机服务<b>按需实时缩放</b>（200MB 内存缓存）。<br/>外推至 <b>30 TB</b> 仅需约 <b>~0.4 GB</b>！</p>
        <div class="bar-bg"><div class="bar-fill" style="width:2%"></div></div>
      </div>

      <div class="stor-card">
        <h4><span>方案 B · 预生成缩略图金字塔</span><span style="color:#38bdf8">~${(thumbGB + 0.2).toFixed(1)} GB</span></h4>
        <p>为 ${totalStations.toLocaleString()} 张照片/多光谱站预生成 640px WebP 缩略图，地图秒开零延迟。<br/>外推至 <b>30 TB</b> 需约 <b>${(thumbGB * scale30).toFixed(0)} GB</b>。</p>
        <div class="bar-bg"><div class="bar-fill" style="width:12%"></div></div>
      </div>

      <div class="stor-card">
        <h4><span>方案 C · 全量 3D 可视化 + 视频抽帧</span><span style="color:#fbbf24">~25–45 GB</span></h4>
        <p>含 1fps 关键帧去重抽样 + 离线 PMTiles 底图与地形（两处主力航区约 1–3GB）。<br/>外推至 <b>30 TB</b> 需约 <b>0.6–1.2 TB</b>。</p>
        <div class="bar-bg"><div class="bar-fill" style="width:45%"></div></div>
      </div>

      <div class="stor-card">
        <h4><span>方案 D · 完整 AI 数据引擎湖仓</span><span style="color:#fb7185">~80–160 GB</span></h4>
        <p>LanceDB 内联 WebP95 关键帧 + DINOv3-SAT 向量 + SAM 3.1 / 语义掩码 + PostGIS。<br/>外推至 <b>30 TB</b> 需约 <b>2.0–3.5 TB NVMe</b>。</p>
        <div class="bar-bg"><div class="bar-fill" style="width:92%"></div></div>
      </div>

      <p style="font-size:11px;color:#94a3b8;line-height:1.45;">
        <b>结论</b>：您当前 C 盘剩余 <b>763 GB</b>，跑当前 1.21TB 目录的 3D 可视化与完整 AI 预标注湖仓绰绰有余；但若推进到群晖 NAS <b>30TB</b> 全量湖仓，建议工作站单独加装 <b>4TB NVMe</b> 热盘。
      </p>
    `;
  }

  function flyToGlobal() {
    SELECTED_FLIGHT = null;
    renderFlightList(document.getElementById("flightSearch").value);
    rebuildPoints();
    rebuildVideoTracks();
    rebuildFrustums(true);
    viewer.camera.flyTo({
      destination: Cesium.Cartesian3.fromDegrees(113.0, 29.2, 2600000),
      duration: 1.1,
    });
  }

  // Load data & initialize
  async function loadAll() {
    try {
      const [sRes, fRes, pRes, vRes] = await Promise.all([
        fetch("data/summary.json"),
        fetch("data/flights.json"),
        fetch("data/photos.json"),
        fetch("data/videos.json"),
      ]);
      SUMMARY = await sRes.json();
      FLIGHTS = await fRes.json();
      const rawP = await pRes.json();
      VIDEOS = await vRes.json();

      FLIGHT_MAP = new Map(FLIGHTS.map(f => [f.flight, f]));

      // Unpack columnar photos.json
      const cols = rawP.cols;
      const gndAccum = new Map();
      PHOTOS = rawP.rows.map(row => {
        const obj = {};
        for (let i = 0; i < cols.length; i++) obj[cols[i]] = row[i];
        const g = obj.absAlt - obj.relAlt;
        if (!gndAccum.has(obj.flight)) gndAccum.set(obj.flight, []);
        gndAccum.get(obj.flight).push(g);
        return obj;
      });
      // Median ground elevation per flight
      for (const [fl, arr] of gndAccum.entries()) {
        arr.sort((a, b) => a - b);
        FLIGHT_GROUND.set(fl, arr[Math.floor(arr.length / 2)]);
      }

      // KPIs
      document.getElementById("dataRootLbl").textContent = SUMMARY.dataRoot;
      document.getElementById("kpiTotalPhotos").textContent = SUMMARY.geoPhotos.toLocaleString();
      document.getElementById("kpiFlights").textContent = SUMMARY.flights.toLocaleString();
      document.getElementById("kpiRtk").textContent = SUMMARY.rtkFixed.toLocaleString();
      document.getElementById("kpiLrf").textContent = SUMMARY.lrfValid.toLocaleString();
      document.getElementById("kpiRawSize").textContent = formatBytes(SUMMARY.totalBytes);
      document.querySelector('.tab-btn[data-tab="flights"]').textContent = `架次 (${SUMMARY.flights})`;

      updateLegend();
      renderRegions();
      renderFlightList();
      renderStorageTab();

      // Default: select first interesting mixed/oblique flight? Better show all points + jump to overview or Guizhou
      rebuildPoints();
      rebuildVideoTracks();
      rebuildFrustums(true);

      // Start overlooking China survey regions
      viewer.camera.setView({
        destination: Cesium.Cartesian3.fromDegrees(113.0, 29.0, 2500000),
      });

      document.getElementById("loading").style.display = "none";
    } catch (err) {
      document.getElementById("loadingText").textContent = "加载数据失败: " + err.message;
      console.error(err);
    }
  }

  // Wire UI Events
  document.querySelectorAll(".tab-btn").forEach(btn => {
    btn.onclick = () => {
      document.querySelectorAll(".tab-btn").forEach(b => b.classList.remove("active"));
      document.querySelectorAll(".tab-body").forEach(b => b.classList.remove("active"));
      btn.classList.add("active");
      document.getElementById("tab-" + btn.dataset.tab).classList.add("active");
    };
  });

  document.getElementById("basemapSel").onchange = (e) => setBasemap(e.target.value);
  document.getElementById("altModeSel").onchange = () => {
    rebuildPoints();
    rebuildVideoTracks();
    rebuildFrustums(true);
    if (SELECTED_PHOTO_IDX >= 0) selectPhoto(SELECTED_PHOTO_IDX, false);
  };
  document.getElementById("colorModeSel").onchange = () => {
    updateLegend();
    rebuildPoints();
    rebuildFrustums(true);
  };
  document.getElementById("chkPoints").onchange = () => rebuildPoints();
  document.getElementById("chkFrustums").onchange = () => rebuildFrustums(true);
  document.getElementById("chkVideos").onchange = () => rebuildVideoTracks();
  document.getElementById("chkDropLines").onchange = () => rebuildPoints();
  document.getElementById("chkTerrain").onchange = async (e) => {
    if (e.target.checked) {
      try {
        viewer.terrainProvider = await Cesium.ArcGISTiledElevationTerrainProvider.fromUrl(
          "https://elevation3d.arcgis.com/arcgis/rest/services/WorldElevation3D/Terrain3D/ImageServer"
        );
        document.getElementById("altModeSel").value = "abs";
        rebuildPoints();
        rebuildVideoTracks();
        rebuildFrustums(true);
      } catch (err) {
        alert("在线 3D 地形加载失败: " + err.message);
        e.target.checked = false;
      }
    } else {
      viewer.terrainProvider = new Cesium.EllipsoidTerrainProvider();
    }
  };

  document.getElementById("frustumLenMode").onchange = () => rebuildFrustums(true);
  document.getElementById("rngFrustumScale").oninput = (e) => {
    const v = parseFloat(e.target.value);
    document.getElementById("valScale").textContent = `${(v / 30).toFixed(1)}× / ${v}m`;
  };
  document.getElementById("rngFrustumScale").onchange = () => rebuildFrustums(true);
  document.getElementById("rngMaxFrustums").oninput = (e) => {
    document.getElementById("valMaxF").textContent = e.target.value;
  };
  document.getElementById("rngMaxFrustums").onchange = () => rebuildFrustums(true);
  document.getElementById("rngAlpha").oninput = (e) => {
    document.getElementById("valAlpha").textContent = parseFloat(e.target.value).toFixed(2);
  };
  document.getElementById("rngAlpha").onchange = () => rebuildFrustums(true);
  document.getElementById("rngPtSize").oninput = (e) => {
    document.getElementById("valPtSize").textContent = e.target.value + "px";
  };
  document.getElementById("rngPtSize").onchange = () => rebuildPoints();

  document.getElementById("kindFilter").onchange = () => { rebuildPoints(); rebuildFrustums(true); };
  document.getElementById("pitchFilter").onchange = () => { rebuildPoints(); rebuildFrustums(true); };
  document.getElementById("chkRtkOnly").onchange = () => { rebuildPoints(); rebuildFrustums(true); };

  document.getElementById("flightSearch").oninput = (e) => renderFlightList(e.target.value);
  document.getElementById("btnAllFlights").onclick = flyToGlobal;
  document.getElementById("btnResetCam").onclick = flyToGlobal;
  document.getElementById("btnResetAll").onclick = flyToGlobal;
  document.getElementById("btnRenderVisibleFrustums").onclick = () => rebuildFrustums(true);

  document.getElementById("inspClose").onclick = () => {
    document.getElementById("inspector").classList.remove("open");
    clearHighlights();
    SELECTED_PHOTO_IDX = -1;
    rebuildPoints();
  };
  document.getElementById("btnPrevPhoto").onclick = () => {
    const pos = FILTERED.indexOf(SELECTED_PHOTO_IDX);
    if (pos > 0) selectPhoto(FILTERED[pos - 1], false);
  };
  document.getElementById("btnNextPhoto").onclick = () => {
    const pos = FILTERED.indexOf(SELECTED_PHOTO_IDX);
    if (pos >= 0 && pos + 1 < FILTERED.length) selectPhoto(FILTERED[pos + 1], false);
  };
  document.getElementById("btnFlyPhoto").onclick = () => {
    if (SELECTED_PHOTO_IDX >= 0) selectPhoto(SELECTED_PHOTO_IDX, true);
  };

  // Full-res modal
  document.getElementById("thumbWrap").onclick = () => {
    const fullUrl = document.getElementById("inspImg").dataset.fullUrl;
    if (!fullUrl) return;
    document.getElementById("modalImg").src = fullUrl;
    document.getElementById("modal").classList.add("open");
  };
  document.getElementById("modalClose").onclick = () => document.getElementById("modal").classList.remove("open");
  document.getElementById("modal").onclick = (e) => {
    if (e.target.id === "modal") document.getElementById("modal").classList.remove("open");
  };

  loadAll();
})();
