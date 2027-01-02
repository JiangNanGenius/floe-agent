#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Only the device-enabled bundle includes the local WebUI and optional GTK frontend.
set -euo pipefail
dest=${1:?bundle directory required}
[[ -d "$dest" ]]
cd "$(dirname "$0")/.."
bash Scripts/stage-tools.sh "$dest"
install -d "$dest/public" "$dest/Desktop" "$dest/Scripts"
install -m644 ../FloeWebUI/public/{index.html,app.css,app.js,brand.png} "$dest/public/"
install -m644 Desktop/{desktop.py,access_panel.py,provider_catalog.py,holiday_effects.py,theme_catalog.py,theme_pack.py,theme_panel.py,theme_scene.py,theme_ambient.py,task_inspector.py,project_compare.py,schedule_panel.py,schedule_runs.py,task_changes.py,task_browser.py,public_page.py,unsent_drafts.py,active_return.py,desktop_preferences.py,settings_search.py,skill_panel.py,task_selection.py,message_menu.py,message_links.py,plan_execution.py,goal_panel.py,web_projects.py,temporary_panel.py,local_reading.py,history_panel.py,history_attachment.py,reading_panel.py,document_preview.py,transcript_text.py,creative_panel.py,creative_store.py,library_panel.py,attachment_selection.py,draft_attachment.py,move_panel.py,workspace_transfer.py,transfer_panel.py,workspace_reveal.py,toolbox_panel.py,toolbox_wifi.py,toolbox_serial.py,toolbox_checksum.py,toolbox_qr.py,toolbox_calculator.py,toolbox_timer.py,toolbox_photo.py,toolbox_scan.py,scan_files.py,floe.css,*-symbolic.svg} "$dest/Desktop/"
install -m644 ../FloeAgent/FloeApp/Resources/ProviderCatalog.json "$dest/Desktop/"
install -m755 Scripts/install-desktop.py "$dest/Scripts/"
install -d "$dest/Desktop/FloeHolidays"
install -m644 ../FloeHolidays/{dates.csv,fixed.csv,ornaments.png,colors.csv,ribbons.png} "$dest/Desktop/FloeHolidays/"
