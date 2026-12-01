This mod is for the free game Luanti, now specifically for the VoxeLibre fork.

Commands;

* pos1 = set the first corner of the area to be edited; uses your position, or /pos1 <x> <y> <z> for explicit coordinates
* pos2 = set the second corner of the area to be edited; uses your position, or /pos2 <x> <y> <z> for explicit coordinates
* fill_type = choose the selection shape: "fill_type rectangle" (default) or "fill_type sphere". Sphere is fitted inside the pos1/pos2 box, so a non-cubic box gives an ellipsoid. Works with replace, fill, delete, randomreplace, forest, deforest, copy, and save
* setnode = set the node for replacing to either the node held or the node specified
* replace = by default no values, replace area selected with setnode; accepts wildcards such as mcl_core:* and "setnode" as a node name. It refuses selections overlapping protected areas unless you are the owner, are allowed, or have protection_bypass
* fill = completely replace everything in the area with setnode or the node specified; accepts wildcards and "setnode"
* delete = replace everything in area with air; accepts wildcards such as mcl_core:* and "setnode"
* randomreplace = /randomreplace [<from1,from2,...>] <to1,to2,...> replaces matching blocks with a random node from the target list; with no source list it uses all solid nodes in the selection. Source entries accept wildcards, setnode, water, and ~=, =~, != or =!
* replace, fill, and randomreplace preserve the replaced node's orientation (param2); undo and redo restore the recorded orientation
* forest = /forest <tree_count> [<tree>] plants that many trees randomly on soil in the selected area and applies bonemeal until they grow. The optional tree uses a friendly name such as oak, pine, birch, spruce or dark oak; technical sapling names still work too. Without a tree name each tree is random. Mangroves cannot be planted, and two-by-two species such as dark oak and pale oak are planted as 2x2 groups. Undo removes the whole grown trees, even where they extend past the selection
* deforest = /deforest needs no parameters and removes connected logs, bark, leaves and saplings, including parts outside the selection; an optional tree pattern narrows the match and accepts wildcards and ~=, =~, != or =!. Undo restores every removed block
* ~=, =~, != or =! before a node filter means the inverse: everything except that match, with air and liquids left alone. All four forms work in replace, fill, delete, randomreplace, deforest, and as the optional forest ground filter
* replace and fill run each new block's constructor; liquids start flowing and mob spawners start spawning after replace, fill, paste, load, undo, and redo
* water = a filter keyword usable with delete, replace, fill, and randomreplace source lists. It means any liquid, so "delete water" removes liquids and "replace water <node>" or "fill water <node>" fills liquids with that node
* copy = save the non-air blocks, their metadata and timers, and any entities in the area to the internal clipboard; the clipboard is trimmed to the outermost blocks, so empty space around them does not add an offset
* rotate = rotate the copied blocks and entities in place by 90, 180, or 270 degrees before pasting. Rotations add up; run rotate with no value to see the current rotation
* paste = load the blocks, metadata, timers, and entities relative to your position
* save = save the selected blocks, their metadata and timers as .txt in replace_data
* load = load a saved slot at pos1
* undo = undo last action, including removing the entities that a paste spawned
* redo = redo last action after being undone, including respawning its entities
* protect = protect the selected area as a named area owned by you; protections are saved in replace_data/protected_areas.txt and reloaded with the world
* add_proct = /add_proct <area_name> <player> grants a player access to a named protected area; /add_protect is an alias
* protected areas block digging and placing for everyone except the owner, players added with add_proct, and players with protection_bypass
* area names use letters, numbers, _, - and ., and a new protection cannot overlap another protection
* while an unauthorized player holds dig against a protected block, they are warned and then hurt after 1 second; damage starts at 1 HP and increases by 1 HP each second until they stop

Playtest: run /pos1 50 50 50 and /pos2 60 60 60 and confirm the selection uses those coordinates. Also create a protection with /protect, then try to dig and place inside it as another player without protection_bypass (the owner and bypass holders are intentionally immune), confirm the damage increases the longer they mine, grant access with /add_proct, then restart the world and confirm the protection and access list are still there. Try /randomreplace mcl_core:dirt,mcl_core:stone mcl_core:sand,mcl_core:gravel and confirm /undo and /redo restore the mixed result, then try /randomreplace mcl_core:sand,mcl_core:gravel with no source list. Try /forest 5 pine on a small grass area, confirm five trees are planted and grow, then /undo and confirm no leaves or logs remain even outside the selection. Redo the forest, run /deforest and confirm connected tree parts outside the selection are removed too, then /undo and confirm the trees return.

Also playtest `/replace` with a selection overlapping a protected area: an unauthorized player should see it rejected with no changes, while the owner, an allowed player, and a player with `protection_bypass` should be able to replace nodes.

Known issue: mob spawners, when filled, can have so many entities that the game will glitch.

Pull requests and comments welcome. This mod was made with the assistance of AI.
