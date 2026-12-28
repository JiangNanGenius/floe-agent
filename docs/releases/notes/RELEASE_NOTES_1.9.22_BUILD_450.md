# Floe Agent 1.9.22 (450)

## 简体中文

- **全屏速度表。** 在工具箱的定位页打开速度表，无需看地图即可查看速度、海拔、行进方向和定位精度。可切换千米每小时、英里每小时或米每秒。
- **路线导航。** 打开空白地图时推迟定位检查，改善窄屏搜索框的输入稳定性，并修复切换音频设备时可能导致应用退出的问题。
- **锁定墙体后摆家具。** 在二维平面单指画墙，双指移动或缩放图纸。锁定墙体后，可直接拖动家具预览新位置，再点“应用”。
- **按需下载 399 款家具与陈设。** 在“摆家具”中按类别、来源或名称查找，收藏常用款。首次下载需要联网，已放置的模型随工程保存。
- **定制柜体。** 在“定制柜与图纸”中从衣柜、餐边柜、鞋柜或书柜开始。放入模型前，先排好列、层板和门板。放入后可调整尺寸与板厚。
- **在三维里直接摆家具。** 拖动家具时可查看位移和贴墙提示。松手后，位置有效就会生效，想还原请点“撤销”。拖动空白处转动视角，双指平移或缩放。切回同楼层的二维平面，选中的家具仍在。重新发起移动后，可选“应用”或“取消”。
- **只让挡视线的外墙让开。** 在三维中点眼睛图标，打开“墙体与门窗”，选“仅近墙半透明”或“仅隐藏近墙”。从屋外看向室内，把画面中心对准外墙中段。只有中心视线先遇到的墙是符合条件的外墙时，这面墙和墙上的门窗才会一起淡化或隐藏，共墙保留。按钮上的“近墙”表示模式已选，正俯视或从室内看时可能没有墙需要隐藏。复位视角、换楼层或退出三维会恢复之前的整组设置。顶面可单独调整，隐藏的墙仍会挡住家具。
- **分别设置每间房的高度。** 用四面相连的直角墙围出房间，点房间查看面积和净高。在未绑定家具或资料的矩形空房内，横向或纵向画一道不低于房高的隔墙。避开门窗和墙板，两端吸附到相对的墙上，再分别点选两侧房间。每间房可跟随层高，也可单独填写房高。吊顶下吊会减少室内净高，不会降低邻室。
- **新增四款离线家具。** 在“二维平面”点“摆家具”，从“全部来源 → 基础模型”中选一件，点落点再按“放置”。加上三抽书桌、单抽床头柜、双层茶几和五层书架，共 14 件。部分内置桌椅支持将椅子推入桌下。若椅子与桌腿发生重叠，请调整位置或朝向。复制时点到窗框或实墙另一侧会清除之前的落点。
- **保留原工程。** 保存修改后，从三维“更多”选“更新墙角…”，可预览符合条件的墙角并另存副本。要导出文件，在同一菜单选“高级 · 导出独立 CAD 副本”。要在空间里继续编辑 CAD，从工作台顶部的“更多”选“另存为…”，再选“2D CAD 工程”或“3D CAD 工程”。

**旧版兼容**　请在启用跟随层高或吊顶下吊前保存工程。首次升级备份的是上次保存的版本，不包含未保存的修改。449 及更早版本打不开使用这些设置的工程。需要回退时，先保存修改，再到三维“更多”选“另存旧版副本…”。只有能核实墙体时才可预览。核对后点“确认并另存副本”。副本使用固定净高和旧式墙端，不保留跟随层高或下吊设置。若副本只保存在工程内，可到“工程备份与副本…”按名称和时间找到它，再另存到空间。请先用旧版打开副本核对，保留原稿。

同步模型配置前请备份设置，避免在一台设备上删除另一台正在编辑的配置。

## English

- **Full-screen speedometer.** Open Speedometer in Toolbox’s Location page to see speed, altitude, course and location accuracy without a map. Choose km/h, mph or m/s.
- **Directions.** An empty planner defers location checks. Search keeps focus on narrow screens, and switching audio devices no longer triggers a main-thread check in the navigation audio callback.
- **Lock walls to arrange furniture.** In 2D Plan, draw with one finger and pan or zoom with two. Lock walls, drag an item to preview the move, then tap Apply.
- **Browse 399 furnishings on demand.** Filter by category or source, search by name, and save favourites. The first download needs an internet connection. Placed models stay with the project.
- **Design a custom cabinet.** In Custom cabinets & sheets, start with a wardrobe, sideboard, shoe cabinet or bookcase. Set columns, shelves and doors before placing the cabinet. You can adjust dimensions and panel thickness afterwards.
- **Move furniture directly in 3D.** Drag an item to see the distance and wall snap. Release to commit a valid move. Tap Undo to reverse it. Drag empty space to orbit or use two fingers to pan and zoom. Return to 2D Plan on the same floor to keep the selection. Start a new move there to use Apply or Cancel.
- **See past the nearest exterior wall.** In 3D, tap the eye and open Walls and openings. Choose Fade nearest wall or Hide nearest wall. From outside, aim the centre of the view at the middle of an exterior wall. Only if the first wall in that line of sight is an eligible exterior wall will it fade or disappear along with its doors and windows. Shared walls stay visible. “Near” shows the selected mode. From inside or straight overhead, no wall may be in the way. Fit view, changing floors or leaving 3D restores the previous setting for all walls. Ceilings have a separate control. Hidden walls still block furniture.
- **Set heights room by room.** Close a rectangle with four connected walls and tap the room to see its area and clear height. In an empty rectangular room with no furniture assignments or linked records, draw a horizontal or vertical divider at least as tall as the room. Keep clear of openings and panels, snap both ends to opposite walls, then select each room separately. Each room can follow the storey height or use its own height. A ceiling drop reduces the clear height without lowering the next room.
- **Place four new items offline.** In 2D Plan, tap Furniture and choose from 14 items under All sources → Basics. Tap a spot, then Place. The new items are a three-drawer writing desk, one-drawer nightstand, two-tier coffee table and five-tier bookcase. For supported built-in tables and chairs, you can tuck the chair under the table. If it overlaps a table leg, adjust its position or orientation. When placing a copy, tapping a window frame or across a solid wall clears the previous destination.
- **Keep your original project.** Save your edits, then choose More → Update wall corners… in 3D to preview eligible walls and save a separate copy. For a file, choose Advanced · Export a CAD copy in the same menu. To edit a CAD project in Space, open More at the top of the workbench, choose Save As…, then choose 2D CAD project or 3D CAD project.

**Older versions**　Save before linking room heights to the storey or adding a ceiling drop. The first upgrade backs up your last save and excludes unsaved edits. Build 449 and earlier cannot open projects using these settings. Before reverting, save your edits. In 3D, choose More → Save a previous-version copy… to preview the result. This requires verifiable walls. Review the preview and tap Save a new copy. This copy uses fixed clear heights and older wall ends, without height links or ceiling drops. If it is stored only inside the project, find it by name and time in Backups & Copies and choose Save to Space. Open the copy in the older version to check it and keep your original.

Back up model settings before syncing. Avoid deleting a configuration on one device while editing it on another.
