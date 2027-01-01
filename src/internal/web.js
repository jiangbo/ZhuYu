// 浏览器宿主接口，通过 Emscripten --js-library 注入。
mergeInto(LibraryManager.library, {
    // 在 Sokol 注册窗口捕获监听器之前安装，编辑时让浏览器先处理按键。
    zhu_text_init: function() {
        const input = document.createElement("input");
        input.tabIndex = -1;
        input.autocomplete = "off";
        input.spellcheck = false;
        input.autocapitalize = "off";
        input.setAttribute("autocorrect", "off");
        input.style.cssText = "position:fixed;opacity:0;pointer-events:none;" +
            "width:1px;height:1px;padding:0;border:0;font-size:16px";
        Module.zhu_input = input;
        let composing = false;
        function commit() {
            if (composing || !input.isConnected) return;
            for (const ch of input.value) {
                const cp = ch.codePointAt(0);
                if (cp >= 32) _zhu_text_code(cp);
            }
            input.value = "";
        }
        input.addEventListener("compositionstart", () => { composing = true; });
        input.addEventListener("compositionend", () => {
            composing = false;
            // 等本次组合的最后一个 input 事件完成。
            queueMicrotask(commit);
        });
        input.oninput = e => {
            if (!e.isComposing) commit();
        };
        input.onbeforeinput = e => {
            if (composing || e.isComposing) return;
            if (e.inputType === "deleteContentBackward") {
                e.preventDefault();
                _zhu_text_code(8);
            }
        };
        input.onblur = () => { composing = false; };
        function capture(e) {
            if (e.target !== input) return;
            if (!composing && !e.isComposing && e.keyCode !== 229 &&
                (e.key === "Enter" || e.key === "Tab" || e.key === "Escape")) {
                return;
            }
            // 放行 keyup 以释放进入编辑前已按住的游戏键。
            e.stopImmediatePropagation();
        }
        window.addEventListener("keydown", capture, true);
        window.addEventListener("keypress", capture, true);
        const canvas = document.getElementById("canvas");
        canvas.addEventListener("mousedown", e => {
            if (input.isConnected) e.preventDefault();
        });
        // 某些移动浏览器只允许在用户手势中弹出软键盘。
        canvas.addEventListener("touchend", () => {
            if (input.isConnected) input.focus({preventScroll: true});
        }, true);
    },

    zhu_text_start: function() {
        const input = Module.zhu_input;
        input.style.left = input.style.top = "0px";
        input.style.height = "1px";
        document.body.appendChild(input);
        input.focus({preventScroll: true});
    },

    zhu_text_rect: function(x, y, h) {
        const input = Module.zhu_input;
        const canvas = document.getElementById("canvas");
        const box = canvas.getBoundingClientRect();
        input.style.left = box.left + x * box.width / canvas.width + "px";
        input.style.top = box.top + y * box.height / canvas.height + "px";
        input.style.height = Math.max(1, h * box.height / canvas.height) + "px";
    },

    zhu_text_stop: function() {
        const input = Module.zhu_input;
        input.blur();
        input.remove();
        input.value = "";
    },

    zhu_system_language: function(out, size) {
        if (typeof navigator === "undefined") return 0;
        const languages = navigator.languages;
        const tag = (languages && languages[0]) || navigator.language;
        if (!tag || tag.length > size) return 0;
        for (let i = 0; i < tag.length; ++i) HEAPU8[out + i] = tag.charCodeAt(i);
        return tag.length;
    },

    // DateTime 按声明顺序保存七个 32 位字段，偏移秒数采用东区为正的约定。
    zhu_local_time: function(seconds, out) {
        const date = new Date(seconds * 1000);
        const local = new Date(0);
        local.setUTCFullYear(date.getFullYear(), date.getMonth(), date.getDate());
        const hour = date.getHours();
        const minute = date.getMinutes();
        local.setUTCHours(hour, minute, date.getSeconds(), 0);
        HEAP32[out >> 2] = date.getFullYear();
        HEAPU32[(out >> 2) + 1] = date.getMonth() + 1;
        HEAPU32[(out >> 2) + 2] = date.getDate();
        HEAPU32[(out >> 2) + 3] = hour;
        HEAPU32[(out >> 2) + 4] = minute;
        HEAPU32[(out >> 2) + 5] = date.getSeconds();
        HEAP32[(out >> 2) + 6] = (local.getTime() - date.getTime()) / 1000;
    },

    // 创建离屏画布并保存唯一的字体状态。
    zhu_font_open__deps: ["$UTF8ToString"],
    zhu_font_open: function(family, weight) {
        const canvas = typeof OffscreenCanvas !== "undefined"
            ? new OffscreenCanvas(1, 1)
            : document.createElement("canvas");
        const context = canvas.getContext("2d", { willReadFrequently: true });
        if (!context) return 1;
        // 字体系统只允许打开一个字体，直接保存供后续调用复用。
        Module.zhu_font = {
            canvas,
            context,
            family: UTF8ToString(family),
            weight,
        };
        return 0;
    },

    // 释放浏览器保存的字体和离屏画布引用。
    zhu_font_close: function() {
        Module.zhu_font = null;
    },

    // 设置像素字号并读取基线和行高度量。
    zhu_font_metrics: function(size, out) {
        const zhuFont = Module.zhu_font;
        zhuFont.style = zhuFont.weight + " " + size + "px " + zhuFont.family;
        zhuFont.context.font = zhuFont.style;
        const metrics = zhuFont.context.measureText("国Mg");
        const ascent = metrics.fontBoundingBoxAscent
            ?? metrics.actualBoundingBoxAscent;
        const descent = metrics.fontBoundingBoxDescent
            ?? metrics.actualBoundingBoxDescent;
        HEAPF32[out >> 2] = ascent;
        HEAPF32[(out >> 2) + 1] = descent;
        HEAPF32[(out >> 2) + 2] = Math.max(size, ascent + descent);
    },

    // 缓冲不足时保留像素，扩容后再次调用只拷贝，不重新生成。
    zhu_font_pixels: function(code, info, out, len) {
        const zhuFont = Module.zhu_font;
        if (zhuFont.pixels) {
            // 扩容后使用当前 Wasm 内存视图拷贝暂存像素。
            HEAPU8.set(zhuFont.pixels, out);
            zhuFont.pixels = null;
            return 0;
        }
        const context = zhuFont.context;
        const text = String.fromCodePoint(code);
        const metrics = context.measureText(text);
        const left = Math.floor(-metrics.actualBoundingBoxLeft);
        const top = Math.ceil(metrics.actualBoundingBoxAscent);
        const width = Math.ceil(metrics.actualBoundingBoxRight) - left;
        const height = top + Math.ceil(metrics.actualBoundingBoxDescent);
        // Char 的内存顺序为 x、y、width、height、advance，基线上方的 y 为负。
        HEAPF32[info >> 2] = left;
        HEAPF32[(info >> 2) + 1] = -top;
        HEAPF32[(info >> 2) + 2] = width;
        HEAPF32[(info >> 2) + 3] = height;
        HEAPF32[(info >> 2) + 4] = metrics.width;
        if (width === 0 || height === 0) return 0;
        // 包含一像素透明边框，Zig 可以将整块数据直接写入上传缓冲。
        const copyWidth = width + 2;
        const copyHeight = height + 2;

        // 修改画布尺寸会重置绘图状态，恢复 metrics 已设置的字体和字号。
        zhuFont.canvas.width = copyWidth;
        zhuFont.canvas.height = copyHeight;
        context.font = zhuFont.style;
        context.textBaseline = "alphabetic";
        context.fillStyle = "white";
        context.fillText(text, 1 - left, 1 + top);
        const pixels = context.getImageData(0, 0, copyWidth, copyHeight).data;
        for (let i = 0; i < pixels.length; i += 4) {
            const a = pixels[i + 3];
            pixels[i] = a;
            pixels[i + 1] = a;
            pixels[i + 2] = a;
        }
        zhuFont.pixels = pixels;
        if (zhuFont.pixels.length > len) return 1;
        // 扩容可能更换 Wasm 内存视图，拷贝时读取当前视图。
        HEAPU8.set(zhuFont.pixels, out);
        zhuFont.pixels = null;
        return 0;
    },

    // 通过媒体查询判断主要指针是否为粗略指针。
    zhu_coarse_pointer: function() {
        return window.matchMedia("(pointer: coarse)").matches ? 1 : 0;
    },

    // 常规布局的位置编号来自浏览器 Gamepad API。
    zhu_gamepad_poll__deps: ["$zhu_gamepad_buttons"],
    // 扳机按键由 Zig 根据模拟值生成。
    $zhu_gamepad_buttons: [
        12, 13, 14, 15, 0, 1, 2, 3,
        9, 8, 10, 11, 4, 5, null, null, 16,
    ],
    zhu_gamepad_poll: function(out) {
        let pads;
        try {
            pads = navigator.getGamepads?.();
        } catch {
            return;
        }
        if (!pads) return;
        const index = out >> 2;
        let buttons = 0;
        let left = 0;
        let right = 0;
        for (const pad of pads) {
            if (!pad?.connected || pad.mapping !== "standard") continue;
            for (let i = 0; i < zhu_gamepad_buttons.length; i++) {
                const index = zhu_gamepad_buttons[i];
                if (index !== null && pad.buttons[index]?.pressed) buttons |= 1 << i;
            }
            const lx = pad.axes[0] ?? 0;
            const ly = pad.axes[1] ?? 0;
            const rx = pad.axes[2] ?? 0;
            const ry = pad.axes[3] ?? 0;
            const l = lx * lx + ly * ly;
            const r = rx * rx + ry * ry;
            if (l > left) {
                left = l;
                HEAPF32[index] = lx;
                HEAPF32[index + 1] = ly;
            }
            if (r > right) {
                right = r;
                HEAPF32[index + 2] = rx;
                HEAPF32[index + 3] = ry;
            }
            const lt = pad.buttons[6]?.value ?? 0;
            const rt = pad.buttons[7]?.value ?? 0;
            HEAPF32[index + 4] = Math.max(HEAPF32[index + 4], lt);
            HEAPF32[index + 5] = Math.max(HEAPF32[index + 5], rt);
        }
        HEAPU32[index + 6] = buttons;
    },

    // 每轮最多请求三次，仅网络错误和 5xx 在等待 1 秒、2 秒后重试。
    zhu_fetch_start__deps: ["$UTF8ToString"],
    zhu_fetch_start: function(lane, path) {
        const jobs = Module.zhu_fetch_jobs || (Module.zhu_fetch_jobs = []);
        const job = new AbortController();
        const name = UTF8ToString(path);
        const file = name.split("/").map(encodeURIComponent).join("/");
        // Closure 会重命名点语法属性，保留与入口 HTML 共用的键名。
        const hashes = Module["zhu_asset_hashes"];
        const hash = hashes && hashes.get(name);
        const url = "assets/" + file + (hash ? "?hash=" + hash : "");
        jobs[lane] = job;
        (async () => {
            let status;
            let data;
            for (const delay of [0, 1000, 2000]) {
                if (delay) {
                    await new Promise(resolve => setTimeout(resolve, delay));
                    if (jobs[lane] !== job) return;
                }
                try {
                    const resp = await fetch(url, { signal: job.signal });
                    if (resp.ok) {
                        data = new Uint8Array(await resp.arrayBuffer());
                        status = 0;
                        break;
                    }
                    status = 1;
                    if (resp.status < 500 || resp.status >= 600) break;
                } catch {
                    status = 3;
                }
                if (jobs[lane] !== job) return;
            }
            if (jobs[lane] !== job) return;
            jobs[lane] = null;
            if (status === 0) {
                const out = _zhu_fetch_alloc(lane, data.length);
                HEAPU8.set(data, out);
            }
            _zhu_fetch_done(lane, status);
        })();
    },

    // 中止全部请求，旧 Promise 不再访问已释放的缓冲区。
    zhu_fetch_stop: function() {
        const jobs = Module.zhu_fetch_jobs || [];
        for (let lane = 0; lane < jobs.length; lane++) {
            const job = jobs[lane];
            jobs[lane] = null;
            if (job) job.abort();
        }
    },

    // 检查浏览器中是否存在存档。
    zhu_file_exists__deps: ["$UTF8ToString"],
    zhu_file_exists: function(name) {
        const path = UTF8ToString(name);
        try {
            return window.localStorage.getItem(path) !== null ? 1 : 0;
        } catch (err) {
            console.error("check file failed:", path, err);
            return 0;
        }
    },

    // 读取存档字节，缓冲区不足时返回所需长度的负值。
    zhu_file_load__deps: ["$UTF8ToString"],
    zhu_file_load: function(name, out, len) {
        const path = UTF8ToString(name);
        try {
            const text = window.localStorage.getItem(path);
            if (text === null) return 0;
            if (text.length > len) return -text.length;
            for (let i = 0; i < text.length; i++) {
                HEAPU8[out + i] = text.charCodeAt(i);
            }
            return text.length;
        } catch (err) {
            console.error("load file failed:", path, err);
            return 0;
        }
    },

    // 每个字节存为一个同值字符。
    zhu_file_save__deps: ["$UTF8ToString"],
    zhu_file_save: function(name, data, len) {
        const path = UTF8ToString(name);
        try {
            let text = "";
            const limit = data + len;
            for (let pos = data; pos < limit; pos += 0x8000) {
                const end = Math.min(pos + 0x8000, limit);
                text += String.fromCharCode(...HEAPU8.subarray(pos, end));
            }
            window.localStorage.setItem(path, text);
            return 0;
        } catch (err) {
            console.error("save file failed:", path, err);
            return 1;
        }
    },
});
