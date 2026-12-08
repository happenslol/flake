-- Rex keymap, kept in line with kitty, ghostty and herdr.
--
-- The Rex server reads this file and hands the bindings to every client that
-- connects, rex-rune included. Apply changes with `rex config reload` (or
-- ctrl+shift+f5 in rex-rune), and inspect the result with `rex keymap`.
-- Client defaults that aren't rebound here keep working.

local dirs = { h = "left", j = "down", k = "up", l = "right" }

-- Give ctrl+k back to the terminal; the session switcher moves to ctrl+shift+k.
rex.unbind("ctrl+k")

-- Fixterm sequences, so programs can tell these apart from Enter and Tab.
local write = "com.superlogical.terminal.write"
rex.bind("ctrl+m", write, { data = "\27[109;5u" })
rex.bind("ctrl+i", write, { data = "\27[105;5u" })
rex.bind("ctrl+;", write, { data = "\27[9;5u" })

-- Clipboard is the client default: ctrl+shift+c / ctrl+shift+v.

-- Font size (instead of zooming the whole interface)
rex.bind("ctrl+=", "client.font.increase")
rex.bind("ctrl+shift+=", "client.font.increase")
rex.bind("ctrl+-", "client.font.decrease")
rex.bind("ctrl+0", "client.font.reset")

rex.bind("ctrl+shift+f5", "client.config.reload")

-- Tabs
rex.bind("ctrl+e>c", "client.tab.new")
rex.bind("ctrl+e>x", "client.tab.close")
rex.bind("ctrl+e>ctrl+h", "client.tab.move", { direction = "left" })
rex.bind("ctrl+e>ctrl+l", "client.tab.move", { direction = "right" })
rex.bind("ctrl+shift+w", "client.tab.close")
rex.bind("alt+[", "client.tab.previous")
rex.bind("alt+]", "client.tab.next")
rex.bind("f2", "client.tab.rename")
for i = 1, 9 do
  rex.bind("alt+" .. i, "client.tab.goto", { index = i })
end

-- ctrl+e twice sends a real ctrl+e
rex.bind("ctrl+e>ctrl+e", "pane.send_key", { key = "ctrl+e" })

-- Panes
rex.bind("ctrl+e>o", "pane.split", { direction = "down" })
rex.bind("ctrl+e>u", "pane.split", { direction = "right" })
rex.bind("ctrl+shift+e", "pane.split", { direction = "down" })
rex.bind("ctrl+shift+o", "pane.split", { direction = "right" })
rex.bind("ctrl+shift+z", "pane.zoom")
rex.bind("ctrl+shift+x", "pane.close")

for key, dir in pairs(dirs) do
  rex.bind("ctrl+e>" .. key, "pane.focus", { direction = dir })
  rex.bind("alt+" .. key, "pane.resize", { direction = dir })
  rex.bind("alt+shift+" .. key, "pane.move", { direction = dir })
end

-- Resize mode, like kitty's ctrl+e>ctrl+r
rex.mode("resize", { exclusive = true })
rex.bind("ctrl+e>ctrl+r", "client.mode.enter", { name = "resize" })
for key, dir in pairs(dirs) do
  rex.bind("resize/" .. key, "pane.resize", { direction = dir })
  rex.bind("resize/shift+" .. key, "pane.resize", { direction = dir, amount = 15 })
end
rex.bind("resize/=", "pane.balance")
rex.bind("resize/enter", "client.mode.exit")
rex.bind("resize/q", "client.mode.exit")

-- Vim copy mode, like ghostty's vim key table and kitty's scrollback in nvim
rex.bind("ctrl+e>v", "pane.copy_mode")

-- Sessions (herdr's spaces)
rex.bind("ctrl+e>a", "session.new")
rex.bind("ctrl+shift+k", "session.switch")
rex.bind("ctrl+shift+pageup", "session.previous")
rex.bind("ctrl+shift+pagedown", "session.next")
rex.bind("shift+f2", "session.rename")
