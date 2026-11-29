-- suite21: libvterm 光标列最小复现(219 你好+2间隙 bug)
-- 喂入与 22:48:33-49 完全相同的 RX 流, 逐步读 cur_pos.col (0-based):
--   prompt redraw → "你" → "好" → " "  (画屏 x = gx + col*cell_w)
-- 远端真相(busybox ash echo): prompt 22 cells → 你=2 好=2 空=1 → col 27
local ffi = require('ffi')
package.path = ';./?.lua;' .. package.path
local VTermFFI = require('vterm_ffi')
local lib = VTermFFI.load('.')
local vt, screen = VTermFFI.newTerminal(lib, 21, 61)

local function utf8_char(cp)
    if cp < 128 then return string.char(cp)
    elseif cp < 2048 then return string.char(192 + math.floor(cp / 64), 128 + cp % 64)
    elseif cp < 65536 then
        return string.char(224 + math.floor(cp / 4096), 128 + math.floor(cp / 64) % 64, 128 + cp % 64)
    end
    return string.char(240 + math.floor(cp / 262144), 128 + math.floor(cp / 4096) % 64,
        128 + math.floor(cp / 64) % 64, 128 + cp % 64)
end

local function mkfeed(v, sc)
    return function(s, tag)
        lib.vterm_input_write(v, s, #s)
        lib.vterm_screen_flush_damage(sc)
        local state = lib.vterm_obtain_state(v)
        local pos = ffi.new('VTermPos')
        lib.vterm_state_get_cursorpos(state, pos)
        print(("%-16s row=%d col=%d"):format(tag, pos.row, pos.col))
    end
end

local feed = mkfeed(vt, screen)
feed("\13/mnt/us/koreader [V]# \27[J", "prompt")
feed("你", "你(单块)")
feed("好", "好(单块)")
feed(" ", "space(单块)")
print("--- 变体: 你好空一次喂 ---")
local vt2, screen2 = VTermFFI.newTerminal(lib, 21, 61)
local feed2 = mkfeed(vt2, screen2)
feed2("\13/mnt/us/koreader [V]# \27[J", "prompt")
feed2("你好 ", "你好空(整块)")
print("--- 变体: 逐 cell 读回 ---")
local cell = ffi.new('VTermScreenCell')
local sc = lib.vterm_obtain_screen(vt)
local row = 0
for c = 20, 30 do
    local p = ffi.new('VTermPos'); p.row = row; p.col = c
    lib.vterm_screen_get_cell(sc, p, cell)
    local chars = ""
    for i = 0, 5 do
        if cell.chars[i] == 0 then break end
        chars = chars .. utf8_char(cell.chars[i])
    end
    print(("  cell[%02d] w=%d chars=%q"):format(c, cell.width, chars))
end
