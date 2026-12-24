-- ============================================================================
-- Pure jj signs, cached background blame, and commit/CL popup
-- Works with both Git-backed and Piper-backed jj repos (read-only via
-- --ignore-working-copy).
-- ============================================================================
do
    local api = vim.api
    local uv = vim.uv

    local jj_config = {
        -- Attach only when .jj exists without .git so colocated repos don't
        -- double-render alongside gitsigns. Set to false once gitsigns is removed.
        pure_jj_only = false,
        signs = {
            add = {text = '┃', hl = 'JjSignsAdd'},
            change = {text = '┃', hl = 'JjSignsChange'},
            delete = {text = '_', hl = 'JjSignsDelete'},
            topdelete = {text = '‾', hl = 'JjSignsTopdelete'},
            changedelete = {text = '~', hl = 'JjSignsChangedelete'}
        },
        current_line_blame_formatter = '<author>, <author_time:%Y-%m-%d> - <summary>',
        blame_delay = 1000,
        update_debounce = 100,
        annotate_start_delay = 250,
        max_file_length = 40000,
        sign_priority = 6,
        virt_text_priority = 100,
        max_concurrent_annotates = 3,
        preview_config = {
            border = 'single',
            style = 'minimal',
            relative = 'cursor',
            row = 0,
            col = 1
        }
    }

    if vim.fn.executable('jj') ~= 1 then return end

    local sign_ns = api.nvim_create_namespace('jjsigns_signs')
    local blame_ns = api.nvim_create_namespace('jjsigns_blame')
    local popup_ns = api.nvim_create_namespace('jjsigns_popup')

    local ANNOTATE_TEMPLATE = table.concat({
        'commit.commit_id()', '++ "\\t" ++ commit.change_id().short()',
        '++ "\\t" ++ if(commit.mine(), "You", if(commit.author().name(), commit.author().name(), commit.author().email()))',
        '++ "\\t" ++ commit.author().timestamp().utc().format("%s")',
        '++ "\\t" ++ if(commit.description(), commit.description().first_line(), "(no description set)")',
        '++ "\\n"'
    }, ' ')

    -- Highlights: mirror GitSigns* (themed by catppuccin) with built-in fallbacks
    -- so colors remain identical even after gitsigns is removed.
    local function hl_exists(name)
        local ok, hl = pcall(api.nvim_get_hl, 0, {name = name, link = false})
        return ok and hl and next(hl) ~= nil
    end

    local function setup_highlights()
        api.nvim_set_hl(0, 'JjSignsAdd', {
            link = hl_exists('GitSignsAdd') and 'GitSignsAdd' or 'Added',
            default = true
        })
        api.nvim_set_hl(0, 'JjSignsChange', {
            link = hl_exists('GitSignsChange') and 'GitSignsChange' or 'Changed',
            default = true
        })
        api.nvim_set_hl(0, 'JjSignsDelete', {
            link = hl_exists('GitSignsDelete') and 'GitSignsDelete' or 'Removed',
            default = true
        })
        api.nvim_set_hl(0, 'JjSignsTopdelete',
                        {link = 'JjSignsDelete', default = true})
        api.nvim_set_hl(0, 'JjSignsChangedelete',
                        {link = 'JjSignsChange', default = true})
        api.nvim_set_hl(0, 'JjSignsCurrentLineBlame', {
            link = hl_exists('GitSignsCurrentLineBlame') and
                'GitSignsCurrentLineBlame' or 'Comment',
            default = true
        })
    end

    setup_highlights()

    -- Simple bounded FIFO/LRU-ish cache
    local function make_cache(max_entries)
        local data = {}
        local order = {}
        return {
            get = function(k) return data[k] end,
            set = function(k, v)
                if data[k] == nil then
                    order[#order + 1] = k
                    if #order > max_entries then
                        local oldest = table.remove(order, 1)
                        data[oldest] = nil
                    end
                end
                data[k] = v
            end
        }
    end

    local file_show_cache = make_cache(200)
    local annotate_cache = make_cache(200)
    local commit_show_cache = make_cache(200)

    local buffers = {} -- bufnr -> state
    local repo_watchers = {} -- root -> { handle, refcount, timer }

    -- Concurrency-capped background annotate queue
    local annotate_active = 0
    local annotate_queue = {}
    local annotate_inflight = {} -- key -> { callbacks = {}, job = nil }

    local function stop_timer(t)
        if t then
            pcall(t.stop, t)
            if not t:is_closing() then pcall(t.close, t) end
        end
    end

    local function jj_cmd(root, args, on_done)
        local cmd = {
            'jj', '--no-pager', '--color=never', '--ignore-working-copy'
        }
        vim.list_extend(cmd, args)
        return vim.system(cmd, {cwd = root, text = false}, function(res)
            vim.schedule(function() on_done(res) end)
        end)
    end

    local function fileset_file(rel_path)
        local escaped = rel_path:gsub('\\', '\\\\'):gsub('"', '\\"')
        return 'file:"' .. escaped .. '"'
    end

    local function normalize_base_text(raw)
        if not raw or raw == '' then return '' end
        raw = raw:gsub('\r\n', '\n')
        if raw:sub(-1) ~= '\n' then raw = raw .. '\n' end
        return raw
    end

    local function get_buf_text(bufnr)
        local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
        if #lines == 1 and lines[1] == '' then return '' end
        return table.concat(lines, '\n') .. '\n'
    end

    local function find_jj_info(bufnr)
        if not api.nvim_buf_is_valid(bufnr) then return nil end
        if vim.bo[bufnr].buftype ~= '' then return nil end
        local bufname = api.nvim_buf_get_name(bufnr)
        if bufname == '' then return nil end
        if api.nvim_buf_line_count(bufnr) > jj_config.max_file_length then
            return nil
        end

        local dir = vim.fs.dirname(bufname)
        if not dir or dir == '' then return nil end

        local jj_dir = vim.fs.find('.jj', {
            path = dir,
            upward = true,
            type = 'directory'
        })[1]
        if not jj_dir then return nil end

        local root = vim.fs.dirname(jj_dir)
        if jj_config.pure_jj_only and uv.fs_stat(root .. '/.git') ~= nil then
            return nil
        end

        local prefix = root:sub(-1) == '/' and root or (root .. '/')
        if bufname:sub(1, #prefix) ~= prefix then return nil end
        local rel_path = bufname:sub(#prefix + 1)
        if rel_path == '' or rel_path:sub(1, 4) == '.jj/' then return nil end

        return root, rel_path, bufname
    end

    -- Map vim.diff indices hunks to gitsigns-equivalent gutter signs
    local function compute_signs(hunks, max_lnum)
        local signs = {}
        for i, h in ipairs(hunks) do
            local count_a, start_b, count_b = h[2], h[3], h[4]
            local next_h = hunks[i + 1]

            if count_b == 0 then
                if start_b == 0 then
                    if max_lnum >= 1 then
                        signs[#signs + 1] = {lnum = 1, type = 'topdelete'}
                    end
                elseif start_b <= max_lnum then
                    signs[#signs + 1] = {lnum = start_b, type = 'delete'}
                end
            elseif count_a == 0 then
                local last = math.min(start_b + count_b - 1, max_lnum)
                for lnum = start_b, last do
                    signs[#signs + 1] = {lnum = lnum, type = 'add'}
                end
            else
                local cend = math.min(start_b + math.min(count_a, count_b) - 1,
                                      max_lnum)
                local next_is_adj_delete =
                    next_h and next_h[4] == 0 and next_h[3] ==
                        (start_b + count_b - 1)
                local is_changedelete = (count_a > count_b) or
                                            next_is_adj_delete

                for lnum = start_b, cend do
                    local stype = (is_changedelete and lnum == cend) and
                                      'changedelete' or 'change'
                    signs[#signs + 1] = {lnum = lnum, type = stype}
                end

                if count_b > count_a then
                    local last = math.min(start_b + count_b - 1, max_lnum)
                    for lnum = cend + 1, last do
                        signs[#signs + 1] = {lnum = lnum, type = 'add'}
                    end
                end
            end
        end
        return signs
    end

    -- Map a 1-based buffer line number back to its 1-based line number in @-.
    -- Returns nil if the line was added or modified relative to @-.
    local function map_line_to_base(hunks, lnum)
        local delta = 0
        for _, h in ipairs(hunks) do
            local count_a, start_b, count_b = h[2], h[3], h[4]
            if count_b == 0 then
                if start_b < lnum then
                    delta = delta + count_a
                else
                    break
                end
            else
                if lnum < start_b then
                    break
                elseif lnum < start_b + count_b then
                    return nil
                else
                    delta = delta + (count_a - count_b)
                end
            end
        end
        return lnum + delta
    end

    local function parse_annotate_output(stdout)
        local lines = {}
        if not stdout or stdout == '' then return lines end
        local idx = 0
        for raw_line in (stdout .. '\n'):gmatch('(.-)\n') do
            if raw_line ~= '' then
                idx = idx + 1
                local commit_id, change_id, author, epoch_str, summary =
                    raw_line:match(
                        '^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$')
                if commit_id then
                    lines[idx] = {
                        commit_id = commit_id,
                        change_id = change_id,
                        author = author,
                        author_time = tonumber(epoch_str),
                        summary = (summary or ''):gsub('\r$', '')
                    }
                end
            end
        end
        return lines
    end

    local function format_blame(entry)
        local fmt = jj_config.current_line_blame_formatter
        local out = fmt:gsub('<author_time:([^>]+)>', function(date_fmt)
            if entry.author_time then
                local ok, formatted =
                    pcall(os.date, date_fmt, entry.author_time)
                if ok and formatted then return formatted end
            end
            return ''
        end)
        out = out:gsub('<author>', function() return entry.author or '' end)
        out = out:gsub('<summary>', function() return entry.summary or '' end)
        out = out:gsub('<commit_id>',
                       function()
            return (entry.commit_id or ''):sub(1, 12)
        end)
        out = out:gsub('<change_id>',
                       function() return entry.change_id or '' end)
        return out
    end

    local function render_signs(state)
        local bufnr = state.bufnr
        if not api.nvim_buf_is_valid(bufnr) or buffers[bufnr] ~= state then
            return
        end
        api.nvim_buf_clear_namespace(bufnr, sign_ns, 0, -1)

        local line_count = api.nvim_buf_line_count(bufnr)
        if line_count > jj_config.max_file_length or state.is_binary then
            state.hunks = {}
            return
        end

        if state.base_loaded ~= true then return end

        if not state.base_exists then
            state.hunks = {}
            local s = jj_config.signs.add
            for lnum = 1, line_count do
                api.nvim_buf_set_extmark(bufnr, sign_ns, lnum - 1, 0, {
                    sign_text = s.text,
                    sign_hl_group = s.hl,
                    priority = jj_config.sign_priority
                })
            end
            return
        end

        local curr_text = get_buf_text(bufnr)
        local hunks = vim.diff(state.base_text, curr_text,
                               {result_type = 'indices'})
        state.hunks = hunks

        local signs = compute_signs(hunks, line_count)
        for _, sign in ipairs(signs) do
            local cfg = jj_config.signs[sign.type]
            if cfg then
                api.nvim_buf_set_extmark(bufnr, sign_ns, sign.lnum - 1, 0, {
                    sign_text = cfg.text,
                    sign_hl_group = cfg.hl,
                    priority = jj_config.sign_priority
                })
            end
        end
    end

    local function clear_blame_virt(state)
        state.blame_ready_lnum = nil
        if api.nvim_buf_is_valid(state.bufnr) then
            api.nvim_buf_clear_namespace(state.bufnr, blame_ns, 0, -1)
        end
    end

    local function set_blame_virt(bufnr, lnum, text)
        if not api.nvim_buf_is_valid(bufnr) then return end
        local line_count = api.nvim_buf_line_count(bufnr)
        if lnum < 1 or lnum > line_count then return end
        api.nvim_buf_set_extmark(bufnr, blame_ns, lnum - 1, 0, {
            id = 1,
            virt_text = {{text, 'JjSignsCurrentLineBlame'}},
            virt_text_pos = 'eol',
            priority = jj_config.virt_text_priority,
            hl_mode = 'combine'
        })
    end

    local function show_blame_for_cursor(state)
        local bufnr = state.bufnr
        if not api.nvim_buf_is_valid(bufnr) or buffers[bufnr] ~= state then
            return
        end
        if api.nvim_get_current_buf() ~= bufnr then return end
        if vim.fn.mode():sub(1, 1) == 'i' then return end
        if state.is_binary or not state.base_loaded then return end

        local lnum = api.nvim_win_get_cursor(0)[1]
        if not state.base_exists then
            set_blame_virt(bufnr, lnum, 'Not Committed Yet')
            return
        end

        local base_lnum = map_line_to_base(state.hunks or {}, lnum)
        if not base_lnum then
            set_blame_virt(bufnr, lnum, 'Not Committed Yet')
            return
        end

        local key = state.cache_key
        local annotated = key and annotate_cache.get(key)
        if not annotated then
            -- Strict gitsigns style: silent while background annotate runs;
            -- remember this line so we render immediately when annotate finishes.
            state.blame_ready_lnum = lnum
            return
        end

        local entry = annotated[base_lnum]
        if entry then set_blame_virt(bufnr, lnum, format_blame(entry)) end
    end

    local function schedule_blame(state)
        clear_blame_virt(state)
        stop_timer(state.blame_timer)
        state.blame_timer = uv.new_timer()
        state.blame_timer:start(jj_config.blame_delay, 0,
                                vim.schedule_wrap(function()
            stop_timer(state.blame_timer)
            state.blame_timer = nil
            show_blame_for_cursor(state)
        end))
    end

    local function key_still_needed(key)
        for _, st in pairs(buffers) do
            if st.cache_key == key and api.nvim_buf_is_valid(st.bufnr) then
                return true
            end
        end
        return false
    end

    local function pump_annotate_queue()
        while annotate_active < jj_config.max_concurrent_annotates and
            #annotate_queue > 0 do
            local item = table.remove(annotate_queue, 1)
            local inflight = annotate_inflight[item.key]
            if not inflight then
                -- already cleared
            elseif not key_still_needed(item.key) and #inflight.callbacks == 0 then
                annotate_inflight[item.key] = nil
            else
                annotate_active = annotate_active + 1
                inflight.job = jj_cmd(item.root, {
                    'file', 'annotate', '-r', item.base_commit, '-T',
                    ANNOTATE_TEMPLATE, '--', item.rel_path
                }, function(res)
                    annotate_active = annotate_active - 1
                    local entry = annotate_inflight[item.key]
                    annotate_inflight[item.key] = nil

                    local parsed = nil
                    if res.code == 0 then
                        parsed = parse_annotate_output(res.stdout)
                        annotate_cache.set(item.key, parsed)
                    end

                    -- Update any buffer whose cursor already waited past blame_delay
                    if parsed then
                        for _, st in pairs(buffers) do
                            if st.cache_key == item.key and st.blame_ready_lnum ~=
                                nil then
                                show_blame_for_cursor(st)
                            end
                        end
                    end

                    if entry then
                        for _, cb in ipairs(entry.callbacks) do
                            cb(parsed, res)
                        end
                    end

                    pump_annotate_queue()
                end)
            end
        end
    end

    local function request_annotate(root, base_commit, rel_path, key, priority,
                                    cb)
        local cached = annotate_cache.get(key)
        if cached then
            if cb then cb(cached) end
            return
        end

        local inflight = annotate_inflight[key]
        if inflight then
            if cb then
                inflight.callbacks[#inflight.callbacks + 1] = cb
            end
            if priority then
                for i, item in ipairs(annotate_queue) do
                    if item.key == key then
                        table.remove(annotate_queue, i)
                        table.insert(annotate_queue, 1, item)
                        break
                    end
                end
            end
            return
        end

        annotate_inflight[key] = {callbacks = cb and {cb} or {}}
        local item = {
            key = key,
            root = root,
            base_commit = base_commit,
            rel_path = rel_path
        }
        if priority then
            table.insert(annotate_queue, 1, item)
        else
            annotate_queue[#annotate_queue + 1] = item
        end
        pump_annotate_queue()
    end

    local function schedule_annotate_warmup(state)
        stop_timer(state.annotate_timer)
        if not state.base_exists or state.is_binary or not state.cache_key then
            return
        end
        if annotate_cache.get(state.cache_key) then return end

        local key = state.cache_key
        local base_commit = state.base_commit
        state.annotate_timer = uv.new_timer()
        state.annotate_timer:start(jj_config.annotate_start_delay, 0,
                                   vim.schedule_wrap(function()
            stop_timer(state.annotate_timer)
            state.annotate_timer = nil
            if buffers[state.bufnr] ~= state or state.cache_key ~= key then
                return
            end
            if not api.nvim_buf_is_valid(state.bufnr) then return end
            local is_current = api.nvim_get_current_buf() == state.bufnr
            request_annotate(state.root, base_commit, state.rel_path, key,
                             is_current)
        end))
    end

    local function load_base_file(state)
        local bufnr = state.bufnr
        local base_commit = state.base_commit
        local key = state.cache_key
        local cached = file_show_cache.get(key)

        local function apply_base(entry)
            if buffers[bufnr] ~= state or state.cache_key ~= key then
                return
            end
            state.base_loaded = true
            state.base_exists = entry.exists
            state.is_binary = entry.is_binary
            state.base_text = entry.text or ''
            render_signs(state)
            if api.nvim_get_current_buf() == bufnr then
                schedule_blame(state)
            end
            schedule_annotate_warmup(state)
        end

        if cached then
            apply_base(cached)
            return
        end

        jj_cmd(state.root, {
            'file', 'show', '-r', base_commit, fileset_file(state.rel_path)
        }, function(res)
            if buffers[bufnr] ~= state or state.cache_key ~= key then
                return
            end
            local entry
            if res.code == 0 then
                local raw = res.stdout or ''
                local is_bin = raw:find('\0', 1, true) ~= nil
                entry = {
                    exists = true,
                    is_binary = is_bin,
                    text = is_bin and '' or normalize_base_text(raw)
                }
            else
                local err = res.stderr or ''
                if err:find('No such path', 1, true) or
                    err:find('No such file', 1, true) then
                    entry = {exists = false, is_binary = false, text = ''}
                else
                    -- Transient or unexpected jj error: don't poison cache
                    return
                end
            end
            file_show_cache.set(key, entry)
            apply_base(entry)
        end)
    end

    local function refresh_base_commit(state)
        local bufnr = state.bufnr
        if state.refreshing_base then return end
        state.refreshing_base = true

        jj_cmd(state.root, {
            'log', '-r', 'coalesce(first_parent(@), root())', '--no-graph',
            '-T', 'commit_id'
        }, function(res)
            state.refreshing_base = false
            if buffers[bufnr] ~= state or not api.nvim_buf_is_valid(bufnr) then
                return
            end
            if res.code ~= 0 then return end

            local commit_id = vim.trim(res.stdout or '')
            if commit_id == '' then return end

            if commit_id ~= state.base_commit or not state.base_loaded then
                state.base_commit = commit_id
                state.cache_key = state.root .. '\0' .. commit_id .. '\0' ..
                                      state.rel_path
                state.base_loaded = false
                load_base_file(state)
            end
        end)
    end

    local function schedule_diff_update(state)
        stop_timer(state.diff_timer)
        state.diff_timer = uv.new_timer()
        state.diff_timer:start(jj_config.update_debounce, 0,
                               vim.schedule_wrap(function()
            stop_timer(state.diff_timer)
            state.diff_timer = nil
            render_signs(state)
        end))
    end

    -- Optional fs watcher on .jj/repo/op_heads/heads (pcall-guarded for CitC/FUSE)
    local function resolve_op_heads_dir(root)
        local repo_path = root .. '/.jj/repo'
        local stat = uv.fs_stat(repo_path)
        if not stat then return nil end
        if stat.type == 'file' then
            local ok, lines = pcall(vim.fn.readfile, repo_path)
            if not ok or not lines[1] or lines[1] == '' then
                return nil
            end
            local target = vim.trim(lines[1])
            if target:sub(1, 1) ~= '/' then
                target = vim.fs.normalize(root .. '/.jj/' .. target)
            end
            repo_path = target
        end
        local heads_dir = repo_path .. '/op_heads/heads'
        local hstat = uv.fs_stat(heads_dir)
        return (hstat and hstat.type == 'directory') and heads_dir or nil
    end

    local function retain_repo_watcher(root)
        local w = repo_watchers[root]
        if w then
            w.refcount = w.refcount + 1
            return
        end

        w = {refcount = 1, handle = nil, timer = nil}
        repo_watchers[root] = w

        local heads_dir = resolve_op_heads_dir(root)
        if not heads_dir then return end

        local ok, handle = pcall(uv.new_fs_event)
        if not ok or not handle then return end

        local started = pcall(handle.start, handle, heads_dir, {}, function(err)
            if err then return end
            vim.schedule(function()
                local cur = repo_watchers[root]
                if not cur then return end
                stop_timer(cur.timer)
                cur.timer = uv.new_timer()
                cur.timer:start(150, 0, vim.schedule_wrap(function()
                    stop_timer(cur.timer)
                    cur.timer = nil
                    for _, st in pairs(buffers) do
                        if st.root == root then
                            refresh_base_commit(st)
                        end
                    end
                end))
            end)
        end)

        if started then
            w.handle = handle
        else
            pcall(handle.close, handle)
        end
    end

    local function release_repo_watcher(root)
        local w = repo_watchers[root]
        if not w then return end
        w.refcount = w.refcount - 1
        if w.refcount <= 0 then
            stop_timer(w.timer)
            if w.handle then
                pcall(w.handle.stop, w.handle)
                if not w.handle:is_closing() then
                    pcall(w.handle.close, w.handle)
                end
            end
            repo_watchers[root] = nil
        end
    end

    local function detach_buf(bufnr)
        local state = buffers[bufnr]
        if not state then return end
        buffers[bufnr] = nil

        stop_timer(state.diff_timer)
        stop_timer(state.blame_timer)
        stop_timer(state.annotate_timer)
        release_repo_watcher(state.root)

        if api.nvim_buf_is_valid(bufnr) then
            api.nvim_buf_clear_namespace(bufnr, sign_ns, 0, -1)
            api.nvim_buf_clear_namespace(bufnr, blame_ns, 0, -1)
        end
        if state.augroup then
            pcall(api.nvim_del_augroup_by_id, state.augroup)
        end
    end

    local function attach_buf(bufnr)
        local root, rel_path, bufname = find_jj_info(bufnr)
        if not root then
            detach_buf(bufnr)
            return
        end

        local existing = buffers[bufnr]
        if existing then
            if existing.root == root and existing.rel_path == rel_path then
                refresh_base_commit(existing)
                return
            end
            detach_buf(bufnr)
        end

        local augroup = api.nvim_create_augroup('JjSignsBuf_' .. bufnr,
                                                {clear = true})
        local state = {
            bufnr = bufnr,
            root = root,
            rel_path = rel_path,
            bufname = bufname,
            augroup = augroup,
            base_commit = nil,
            cache_key = nil,
            base_loaded = false,
            base_exists = false,
            is_binary = false,
            base_text = '',
            hunks = {},
            diff_timer = nil,
            blame_timer = nil,
            annotate_timer = nil,
            blame_ready_lnum = nil,
            refreshing_base = false,
            popup_win = nil
        }
        buffers[bufnr] = state
        retain_repo_watcher(root)

        api.nvim_create_autocmd({'TextChanged', 'TextChangedI'}, {
            group = augroup,
            buffer = bufnr,
            callback = function()
                schedule_diff_update(state)
                clear_blame_virt(state)
            end
        })

        api.nvim_create_autocmd('BufWritePost', {
            group = augroup,
            buffer = bufnr,
            callback = function()
                schedule_diff_update(state)
                refresh_base_commit(state)
            end
        })

        api.nvim_create_autocmd({'CursorMoved', 'BufEnter', 'InsertLeave'}, {
            group = augroup,
            buffer = bufnr,
            callback = function() schedule_blame(state) end
        })

        api.nvim_create_autocmd({'CursorMovedI', 'InsertEnter', 'BufLeave'}, {
            group = augroup,
            buffer = bufnr,
            callback = function()
                stop_timer(state.blame_timer)
                state.blame_timer = nil
                clear_blame_virt(state)
            end
        })

        api.nvim_create_autocmd({'BufWipeout', 'BufDelete'},
                                {
            group = augroup,
            buffer = bufnr,
            callback = function() detach_buf(bufnr) end
        })

        refresh_base_commit(state)
    end

    -- Blame popup (:JjBlame) showing full commit description & Piper CL (cl/xxx)
    local function open_blame_popup(state, lines)
        local src_buf = state.bufnr
        if not api.nvim_buf_is_valid(src_buf) then return end

        -- Trim trailing empty lines
        while #lines > 1 and lines[#lines] == '' do table.remove(lines) end
        if #lines == 0 then lines = {'(no commit info)'} end

        local max_width = math.max(40, math.floor(vim.o.columns * 0.7))
        local max_height = math.max(10, math.floor(vim.o.lines * 0.6))
        local width = 0
        for _, l in ipairs(lines) do
            width = math.max(width, api.nvim_strwidth(l))
        end
        width = math.min(math.max(width, 20), max_width)
        local height = math.min(#lines, max_height)

        local pbuf = api.nvim_create_buf(false, true)
        vim.bo[pbuf].buftype = 'nofile'
        vim.bo[pbuf].bufhidden = 'wipe'
        vim.bo[pbuf].swapfile = false
        api.nvim_buf_set_lines(pbuf, 0, -1, false, lines)
        vim.bo[pbuf].modifiable = false

        -- Highlight header labels and Piper CL references (cl/123456)
        for idx, l in ipairs(lines) do
            local header_end = l:match('^()%u[%a%s]+:')
            if header_end then
                local colon = l:find(':', 1, true)
                if colon then
                    api.nvim_buf_set_extmark(pbuf, popup_ns, idx - 1, 0, {
                        end_col = colon,
                        hl_group = 'Title'
                    })
                end
            end
            local s = 1
            while true do
                local cs, ce = l:find('cl/%d+', s)
                if not cs then break end
                api.nvim_buf_set_extmark(pbuf, popup_ns, idx - 1, cs - 1, {
                    end_col = ce,
                    hl_group = 'DiagnosticInfo'
                })
                s = ce + 1
            end
        end

        local win_opts = vim.tbl_extend('force', jj_config.preview_config, {
            width = width,
            height = height,
            focusable = true
        })
        local pwin = api.nvim_open_win(pbuf, false, win_opts)
        vim.wo[pwin].wrap = true
        vim.wo[pwin].linebreak = true
        state.popup_win = pwin

        local close_popup = function()
            if api.nvim_win_is_valid(pwin) then
                pcall(api.nvim_win_close, pwin, true)
            end
            if state.popup_win == pwin then state.popup_win = nil end
        end

        vim.keymap.set('n', 'q', close_popup,
                       {buffer = pbuf, silent = true, nowait = true})
        vim.keymap.set('n', '<Esc>', close_popup,
                       {buffer = pbuf, silent = true, nowait = true})

        local close_grp = api.nvim_create_augroup('JjBlamePopup_' .. pbuf,
                                                  {clear = true})
        api.nvim_create_autocmd({
            'CursorMoved', 'CursorMovedI', 'InsertEnter', 'BufHidden',
            'BufLeave'
        }, {
            group = close_grp,
            buffer = src_buf,
            callback = function()
                if state.focusing_popup or api.nvim_get_current_win() == pwin then
                    return
                end
                close_popup()
                pcall(api.nvim_del_augroup_by_id, close_grp)
            end
        })

        api.nvim_create_autocmd('BufLeave', {
            group = close_grp,
            buffer = pbuf,
            callback = function()
                close_popup()
                pcall(api.nvim_del_augroup_by_id, close_grp)
            end
        })
    end

    local function show_commit_popup(state, commit_id, header_line, use_cache)
        local cache_k = state.root .. '\0' .. commit_id
        local cached = use_cache and commit_show_cache.get(cache_k)
        if cached then
            local lines = vim.deepcopy(cached)
            if header_line then
                table.insert(lines, 1, '')
                table.insert(lines, 1, header_line)
            end
            open_blame_popup(state, lines)
            return
        end

        jj_cmd(state.root, {'show', '--no-patch', commit_id}, function(res)
            if res.code ~= 0 then
                local fallback = header_line and {header_line} or
                                     {
                        'jj show failed: ' .. vim.trim(res.stderr or '')
                    }
                open_blame_popup(state, fallback)
                return
            end
            local lines = vim.split(res.stdout or '', '\n', {plain = true})
            if use_cache then commit_show_cache.set(cache_k, lines) end
            local out = vim.deepcopy(lines)
            if header_line then
                table.insert(out, 1, '')
                table.insert(out, 1, header_line)
            end
            open_blame_popup(state, out)
        end)
    end

    local function jj_blame_line()
        local bufnr = api.nvim_get_current_buf()
        local state = buffers[bufnr]
        if not state then
            vim.notify('JjBlame: buffer is not attached to a jj repository',
                       vim.log.levels.INFO)
            return
        end

        -- Second invocation focuses the open popup (so you can yank cl/xxx or scroll)
        if state.popup_win and api.nvim_win_is_valid(state.popup_win) then
            state.focusing_popup = true
            pcall(api.nvim_set_current_win, state.popup_win)
            state.focusing_popup = false
            return
        end

        if not state.base_loaded then
            vim.notify('JjBlame: loading repository state...',
                       vim.log.levels.INFO)
            return
        end

        local lnum = api.nvim_win_get_cursor(0)[1]
        local base_lnum = state.base_exists and
                              map_line_to_base(state.hunks or {}, lnum) or nil
        if not base_lnum then
            show_commit_popup(state, '@', 'Not Committed Yet (working copy @)',
                              false)
            return
        end

        local key = state.cache_key
        local annotated = key and annotate_cache.get(key)
        if annotated then
            local entry = annotated[base_lnum]
            if entry and entry.commit_id then
                show_commit_popup(state, entry.commit_id, nil, true)
            else
                vim.notify('JjBlame: no annotation found for line ' .. lnum,
                           vim.log.levels.WARN)
            end
            return
        end

        vim.notify('JjBlame: running jj file annotate in background...',
                   vim.log.levels.INFO)
        request_annotate(state.root, state.base_commit, state.rel_path, key,
                         true, function(parsed)
            if not parsed then
                vim.notify('JjBlame: jj file annotate failed',
                           vim.log.levels.ERROR)
                return
            end
            if api.nvim_get_current_buf() ~= bufnr or buffers[bufnr] ~= state then
                return
            end
            local entry = parsed[base_lnum]
            if entry and entry.commit_id then
                show_commit_popup(state, entry.commit_id, nil, true)
            end
        end)
    end

    api.nvim_create_user_command('JjBlame', jj_blame_line, {
        desc = 'Show full jj commit description and Piper CL number for current line'
    })

    local main_group = api.nvim_create_augroup('JjSignsMain', {clear = true})

    api.nvim_create_autocmd('ColorScheme',
                            {group = main_group, callback = setup_highlights})

    api.nvim_create_autocmd({'BufReadPost', 'BufNewFile', 'BufEnter'}, {
        group = main_group,
        callback = function(args) attach_buf(args.buf) end
    })

    api.nvim_create_autocmd('FocusGained', {
        group = main_group,
        callback = function()
            for _, st in pairs(buffers) do refresh_base_commit(st) end
        end
    })

    api.nvim_create_autocmd('VimLeavePre', {
        group = main_group,
        callback = function()
            for _, bufnr in ipairs(vim.tbl_keys(buffers)) do
                detach_buf(bufnr)
            end
        end
    })

    -- Attach to any buffers already open when this config is sourced
    for _, bufnr in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_loaded(bufnr) then attach_buf(bufnr) end
    end
end
