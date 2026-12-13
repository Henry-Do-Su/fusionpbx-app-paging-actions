<?php
/*
        Paging Actions for FusionPBX
        Version: MPL 1.1

        The contents of this file are subject to the Mozilla Public License Version
        1.1 (the "License"); you may not use this file except in compliance with
        the License. You may obtain a copy of the License at
        http://www.mozilla.org/MPL/

        Software distributed under the License is distributed on an "AS IS" basis,
        WITHOUT WARRANTY OF ANY KIND, either express or implied. See the License
        for the specific language governing rights and limitations under the
        License.

        The Original Code is Paging Actions for FusionPBX.

        The Initial Developer of the Original Code is
        Henry Dobinson
        Portions created by the Initial Developer are Copyright (C) 2026
        the Initial Developer. All Rights Reserved.
*/

        require_once dirname(__DIR__, 2) . "/resources/require.php";
        require_once "resources/check_auth.php";

        if (!(permission_exists('paging_action_add') || permission_exists('paging_action_edit'))) {
                echo "access denied";
                exit;
        }

        $language = new text;
        $text = $language->get();

//set the defaults
        $paging_action = [
                'paging_action_uuid' => '',
                'dialplan_uuid' => '',
                'cancel_dialplan_uuid' => '',
                'paging_action_name' => '',
                'paging_action_type' => 'broadcast',
                'paging_action_extension' => '',
                'paging_action_cancel_extension' => '',
                'paging_action_pin_number' => '',
                'paging_action_destination_mode' => 'selected',
                'paging_action_destinations' => '',
                'paging_action_audio_source' => 'recording',
                'paging_action_recording_uuid' => '',
                'paging_action_file' => '',
                'paging_action_loops' => '0',
                'paging_action_timeout' => '3600',
                'paging_action_persistent' => 'false',
                'paging_action_skip_busy' => 'false',
                'paging_action_caller_id_name' => '',
                'paging_action_caller_id_number' => '',
                'paging_action_enabled' => 'true',
                'paging_action_description' => '',
        ];
        $errors = [];
        $domain_name = $_SESSION['domain_name'];

        $url_params = [];
        if (is_numeric($_GET['page'] ?? '')) { $url_params['page'] = $_GET['page']; }
        if (!empty($_GET['order_by'])) { $url_params['order_by'] = preg_replace('#[^a-zA-Z0-9_\-]#', '', $_GET['order_by']); }
        if (!empty($_GET['order'])) { $url_params['order'] = $_GET['order'] === 'desc' ? 'desc' : 'asc'; }
        if (!empty($_GET['search']) && is_string($_GET['search'])) { $url_params['search'] = $_GET['search']; }
        $query_string = http_build_query($url_params);

        $paging_action_uuid = $_REQUEST['id'] ?? ($_POST['paging_action_uuid'] ?? '');
        if (is_uuid($paging_action_uuid)) {
                $action = 'update';
                if (!permission_exists('paging_action_edit')) {
                        echo "access denied";
                        exit;
                }
        }
        else {
                $action = 'add';
                $paging_action_uuid = '';
                if (!permission_exists('paging_action_add')) {
                        echo "access denied";
                        exit;
                }
        }

        $existing = null;
        if ($action == 'update') {
                $sql = "select * from v_paging_actions ";
                $sql .= "where paging_action_uuid = :paging_action_uuid ";
                $sql .= "and domain_uuid = :domain_uuid ";
                $parameters['paging_action_uuid'] = $paging_action_uuid;
                $parameters['domain_uuid'] = $domain_uuid;
                $existing = $database->select($sql, $parameters, 'row');
                unset($sql, $parameters);
                if (empty($existing)) {
                        echo "access denied";
                        exit;
                }
                foreach ($paging_action as $key => $value) {
                        if (isset($existing[$key])) {
                                $paging_action[$key] = (string) $existing[$key];
                        }
                }
                foreach (['paging_action_persistent', 'paging_action_skip_busy', 'paging_action_enabled'] as $key) {
                        $paging_action[$key] = in_array($existing[$key] ?? false, [true, 'true', 't', '1', 1], true) ? 'true' : 'false';
                }
        }

        $sql = "select extension, effective_caller_id_name, description ";
        $sql .= "from v_extensions ";
        $sql .= "where domain_uuid = :domain_uuid ";
        $sql .= "and enabled = 'true' ";
        $sql .= "order by extension asc ";
        $parameters['domain_uuid'] = $domain_uuid;
        $extensions = $database->select($sql, $parameters, 'all');
        unset($sql, $parameters);
        if (!is_array($extensions)) { $extensions = []; }

        $sql = "select recording_uuid, recording_name, recording_filename ";
        $sql .= "from v_recordings ";
        $sql .= "where domain_uuid = :domain_uuid ";
        $sql .= "order by recording_name asc ";
        $parameters['domain_uuid'] = $domain_uuid;
        $recordings = $database->select($sql, $parameters, 'all');
        unset($sql, $parameters);
        if (!is_array($recordings)) { $recordings = []; }

        if (!empty($_POST)) {

                //validate the token
                        $token = new token;
                        if (!$token->validate($_SERVER['PHP_SELF'])) {
                                message::add($text['message-invalid_token'], 'negative');
                                header('Location: paging_actions.php');
                                exit;
                        }

                //process the http post data by submitted action
                        if (!empty($_POST['action']) && $action == 'update') {
                                $array[0]['checked'] = 'true';
                                $array[0]['uuid'] = $paging_action_uuid;
                                $obj = new paging_actions(['database' => $database, 'settings' => $settings]);
                                switch ($_POST['action']) {
                                        case 'copy':
                                                $obj->copy($array);
                                                header('Location: paging_actions.php');
                                                exit;
                                        case 'delete':
                                                $obj->delete($array);
                                                header('Location: paging_actions.php');
                                                exit;
                                }
                        }

                        $paging_action['paging_action_name'] = trim((string) ($_POST['paging_action_name'] ?? ''));
                        $paging_action['paging_action_type'] = ($_POST['paging_action_type'] ?? '') === 'page' ? 'page' : 'broadcast';
                        $paging_action['paging_action_extension'] = trim((string) ($_POST['paging_action_extension'] ?? ''));
                        $paging_action['paging_action_cancel_extension'] = trim((string) ($_POST['paging_action_cancel_extension'] ?? ''));
                        $paging_action['paging_action_pin_number'] = trim((string) ($_POST['paging_action_pin_number'] ?? ''));
                        $paging_action['paging_action_destination_mode'] = ($_POST['paging_action_destination_mode'] ?? '') === 'all' ? 'all' : 'selected';
                        $posted_extensions = is_array($_POST['destination_extensions'] ?? null) ? $_POST['destination_extensions'] : [];
                        $paging_action['paging_action_destinations'] = paging_actions::sanitize_destinations(
                                implode(',', array_map('strval', $posted_extensions)).','.($_POST['destination_additional'] ?? '')
                        );
                        $paging_action['paging_action_loops'] = trim((string) ($_POST['paging_action_loops'] ?? '0'));
                        $paging_action['paging_action_timeout'] = trim((string) ($_POST['paging_action_timeout'] ?? '0'));
                        $paging_action['paging_action_persistent'] = ($_POST['paging_action_persistent'] ?? '') === 'true' ? 'true' : 'false';
                        $paging_action['paging_action_skip_busy'] = ($_POST['paging_action_skip_busy'] ?? '') === 'true' ? 'true' : 'false';
                        $paging_action['paging_action_enabled'] = ($_POST['paging_action_enabled'] ?? '') === 'false' ? 'false' : 'true';
                        $paging_action['paging_action_description'] = trim((string) ($_POST['paging_action_description'] ?? ''));
                        if (permission_exists('paging_action_caller_id')) {
                                $paging_action['paging_action_caller_id_name'] = trim((string) ($_POST['paging_action_caller_id_name'] ?? ''));
                                $paging_action['paging_action_caller_id_number'] = trim((string) ($_POST['paging_action_caller_id_number'] ?? ''));
                        }

                        $posted_source = ($_POST['paging_action_audio_source'] ?? 'recording') === 'file' ? 'file' : 'recording';
                        if ($posted_source === 'file' && permission_exists('paging_action_file')) {
                                $paging_action['paging_action_audio_source'] = 'file';
                                $paging_action['paging_action_file'] = trim((string) ($_POST['paging_action_file'] ?? ''));
                        }
                        elseif ($posted_source === 'recording') {
                                $posted_recording_uuid = is_uuid($_POST['paging_action_recording_uuid'] ?? '') ? $_POST['paging_action_recording_uuid'] : '';
                                $keep_file = $posted_recording_uuid === ''
                                        && !permission_exists('paging_action_file')
                                        && ($existing['paging_action_audio_source'] ?? '') === 'file';
                                if (!$keep_file) {
                                        //(otherwise the file path an administrator set stays as it is)
                                        $paging_action['paging_action_audio_source'] = 'recording';
                                        $paging_action['paging_action_recording_uuid'] = $posted_recording_uuid;
                                        $paging_action['paging_action_file'] = '';
                                }
                        }

                        $obj = new paging_actions(['database' => $database, 'settings' => $settings]);
                        $is_broadcast = $paging_action['paging_action_type'] === 'broadcast';
                        if (!$is_broadcast) {
                                $paging_action['paging_action_cancel_extension'] = '';
                                $paging_action['paging_action_persistent'] = 'false';
                        }

                        if ($paging_action['paging_action_name'] === '') {
                                $errors[] = $text['message-required']." ".$text['label-paging_action_name'];
                        }

                        $codes = ['paging_action_extension' => true, 'paging_action_cancel_extension' => false];
                        foreach ($codes as $field => $required) {
                                $code = $paging_action[$field];
                                if ($code === '') {
                                        if ($required) { $errors[] = $text['message-required']." ".$text['label-'.$field]; }
                                        continue;
                                }
                                if ($code !== paging_actions::sanitize_code($code) || strlen($code) > 20) {
                                        $errors[] = $text['label-'.$field]." ".$text['message-code_format'];
                                }
                                elseif ($paging_action['paging_action_enabled'] === 'true' && $obj->code_in_use($domain_uuid, $code, $paging_action_uuid, $field === 'paging_action_cancel_extension' ? 'cancel' : 'start')) {
                                        $errors[] = $text['label-'.$field]." ".$code." ".$text['message-code_in_use'];
                                }
                        }
                        if ($paging_action['paging_action_extension'] !== '' && $paging_action['paging_action_extension'] === $paging_action['paging_action_cancel_extension']) {
                                $errors[] = $text['message-codes_equal'];
                        }

                        if ($paging_action['paging_action_pin_number'] !== '') {
                                foreach (preg_split('/[\s,;]+/', $paging_action['paging_action_pin_number'], -1, PREG_SPLIT_NO_EMPTY) as $pin) {
                                        if (!preg_match('/^\d{2,20}$/', $pin)) {
                                                $errors[] = $text['message-pin_format'];
                                                break;
                                        }
                                }
                        }

                        if ($paging_action['paging_action_destination_mode'] === 'selected' && $paging_action['paging_action_destinations'] === '') {
                                $errors[] = $text['message-destinations_required'];
                        }

                        if (!ctype_digit($paging_action['paging_action_loops'])) { $paging_action['paging_action_loops'] = '0'; }
                        if (!ctype_digit($paging_action['paging_action_timeout'])) { $paging_action['paging_action_timeout'] = '0'; }

                        $audio_file = '';
                        if ($is_broadcast) {
                                $audio_file = $obj->audio_file($paging_action + ['domain_uuid' => $domain_uuid], $domain_name);
                                if ($audio_file === '') {
                                        $errors[] = $text['message-audio_required'];
                                }
                                elseif (!paging_actions::valid_file($audio_file)) {
                                        $errors[] = $text['message-file_format']." ".$audio_file;
                                }
                        }

                        if (empty($errors)) {
                                $row = $paging_action;
                                $row['paging_action_uuid'] = $action == 'update' ? $paging_action_uuid : uuid();
                                $row['domain_uuid'] = $domain_uuid;
                                $row['dialplan_uuid'] = $existing['dialplan_uuid'] ?? '';
                                $row['cancel_dialplan_uuid'] = $existing['cancel_dialplan_uuid'] ?? '';
                                $row = $obj->save($row, $domain_name);

                                message::add($text[$action == 'add' ? 'message-add' : 'message-update']);

                                //things the person should know about, without blocking the save
                                $conflicts = $obj->conflicts($row);
                                if (!empty($conflicts)) {
                                        message::add($text['message-conflict']." ".escape(implode(', ', $conflicts)), 'alert', 10000);
                                }
                                $sharers = $paging_action['paging_action_enabled'] === 'true' ? $obj->cancel_sharers($row) : [];
                                if (!empty($sharers)) {
                                        message::add($text['message-cancel_shared']." ".escape(implode(', ', $sharers)), 'positive', 10000);
                                }
                                if ($is_broadcast && !file_exists($audio_file)) {
                                        message::add($text['message-file_missing']." ".escape($audio_file), 'alert', 10000);
                                }

                                header('Location: paging_action_edit.php?id='.urlencode($row['paging_action_uuid']).($query_string ? '&'.$query_string : ''));
                                exit;
                        }
        }

//split the saved destinations into known extensions (checkboxes) and everything else (text box)
        $known_extensions = [];
        foreach ($extensions as $extension) {
                $known_extensions[(string) $extension['extension']] = true;
        }
        $selected_extensions = [];
        $additional_destinations = [];
        foreach (array_filter(explode(',', $paging_action['paging_action_destinations'])) as $destination) {
                if (isset($known_extensions[$destination])) {
                        $selected_extensions[$destination] = true;
                }
                else {
                        $additional_destinations[] = $destination;
                }
        }

        $object = new token;
        $token = $object->create($_SERVER['PHP_SELF']);

        $document['title'] = $text['title-paging_action'];
        require_once "resources/header.php";

        echo "<script type='text/javascript'>\n";
        echo "  function paging_action_update_form() {\n";
        echo "          var broadcast = document.getElementById('paging_action_type').value == 'broadcast';\n";
        echo "          var rows = document.querySelectorAll('.broadcast_only');\n";
        echo "          for (var i = 0; i < rows.length; i++) { rows[i].style.display = broadcast ? '' : 'none'; }\n";
        echo "          var selected = document.getElementById('paging_action_destination_mode').value == 'selected';\n";
        echo "          document.getElementById('destinations_selected').style.display = selected ? '' : 'none';\n";
        echo "          document.getElementById('destinations_all').style.display = selected ? 'none' : '';\n";
        echo "          var source = document.getElementById('paging_action_audio_source');\n";
        echo "          var file = source && source.value == 'file';\n";
        echo "          document.getElementById('audio_recording').style.display = file ? 'none' : '';\n";
        echo "          var audio_file = document.getElementById('audio_file');\n";
        echo "          if (audio_file) { audio_file.style.display = file ? '' : 'none'; }\n";
        echo "  }\n";
        echo "  function paging_action_filter(value) {\n";
        echo "          value = value.toLowerCase();\n";
        echo "          var items = document.querySelectorAll('#destination_list label');\n";
        echo "          for (var i = 0; i < items.length; i++) {\n";
        echo "                  items[i].style.display = items[i].textContent.toLowerCase().indexOf(value) == -1 ? 'none' : 'block';\n";
        echo "          }\n";
        echo "  }\n";
        echo "  function paging_action_check(state) {\n";
        echo "          var items = document.querySelectorAll('#destination_list label');\n";
        echo "          for (var i = 0; i < items.length; i++) {\n";
        echo "                  if (items[i].style.display != 'none') { items[i].querySelector('input').checked = state; }\n";
        echo "          }\n";
        echo "          paging_action_count();\n";
        echo "  }\n";
        echo "  function paging_action_count() {\n";
        echo "          document.getElementById('destination_count').textContent = document.querySelectorAll('#destination_list input:checked').length;\n";
        echo "  }\n";
        echo "  document.addEventListener('DOMContentLoaded', function() { paging_action_update_form(); paging_action_count(); });\n";
        echo "</script>\n";

        echo "<form name='frm' id='frm' method='post' action=''>\n";

        echo "<div class='action_bar' id='action_bar'>\n";
        echo "  <div class='heading'><b>".$text['title-paging_action']."</b></div>\n";
        echo "  <div class='actions'>\n";
        echo button::create(['type'=>'button','label'=>$text['button-back'],'icon'=>$settings->get('theme', 'button_icon_back', ''),'id'=>'btn_back','collapse'=>'hide-xs','style'=>'margin-right: 15px;','link'=>'paging_actions.php'.($query_string ? '?'.$query_string : '')]);
        if ($action == 'update') {
                if (permission_exists('paging_action_add')) {
                        echo button::create(['type'=>'button','label'=>$text['button-copy'],'icon'=>$settings->get('theme', 'button_icon_copy', ''),'id'=>'btn_copy','name'=>'btn_copy','style'=>'margin-left: 15px;','onclick'=>"modal_open('modal-copy','btn_copy');"]);
                }
                if (permission_exists('paging_action_delete')) {
                        echo button::create(['type'=>'button','label'=>$text['button-delete'],'icon'=>$settings->get('theme', 'button_icon_delete', ''),'id'=>'btn_delete','name'=>'btn_delete','style'=>'margin-left: 15px;','onclick'=>"modal_open('modal-delete','btn_delete');"]);
                }
        }
        echo button::create(['type'=>'submit','label'=>$text['button-save'],'icon'=>$settings->get('theme', 'button_icon_save', ''),'id'=>'btn_save','collapse'=>'hide-xs','style'=>'margin-left: 15px;']);
        echo "  </div>\n";
        echo "  <div style='clear: both;'></div>\n";
        echo "</div>\n";

        echo $text['title_description-paging_actions']."\n";
        echo "<br /><br />\n";

        if ($action == 'update') {
                if (permission_exists('paging_action_add')) {
                        echo modal::create(['id'=>'modal-copy','type'=>'copy','actions'=>button::create(['type'=>'submit','label'=>$text['button-continue'],'icon'=>'check','id'=>'btn_copy','style'=>'float: right; margin-left: 15px;','collapse'=>'never','name'=>'action','value'=>'copy','onclick'=>"modal_close();"])]);
                }
                if (permission_exists('paging_action_delete')) {
                        echo modal::create(['id'=>'modal-delete','type'=>'delete','actions'=>button::create(['type'=>'submit','label'=>$text['button-continue'],'icon'=>'check','id'=>'btn_delete','style'=>'float: right; margin-left: 15px;','collapse'=>'never','name'=>'action','value'=>'delete','onclick'=>"modal_close();"])]);
                }
        }

        if (!empty($errors)) {
                echo "<div class='card' style='border-left: 4px solid #d9534f; padding: 12px 16px; margin-bottom: 20px;'>\n";
                foreach ($errors as $error) {
                        echo "  ".escape($error)."<br />\n";
                }
                echo "</div>\n";
        }

        echo "<div class='card'>\n";
        echo "<table width='100%' border='0' cellpadding='0' cellspacing='0'>\n";

        echo "<tr>\n";
        echo "<td width='30%' class='vncellreq' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_name']."\n";
        echo "</td>\n";
        echo "<td width='70%' class='vtable' align='left'>\n";
        echo "  <input class='formfld' type='text' name='paging_action_name' maxlength='64' value='".escape($paging_action['paging_action_name'])."' required='required'>\n";
        echo "<br />\n";
        echo $text['description-paging_action_name']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr>\n";
        echo "<td class='vncellreq' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_type']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <select class='formfld' id='paging_action_type' name='paging_action_type' onchange='paging_action_update_form();'>\n";
        echo "          <option value='broadcast' ".($paging_action['paging_action_type'] == 'broadcast' ? "selected='selected'" : '').">".$text['option-broadcast']."</option>\n";
        echo "          <option value='page' ".($paging_action['paging_action_type'] == 'page' ? "selected='selected'" : '').">".$text['option-page']."</option>\n";
        echo "  </select>\n";
        echo "<br />\n";
        echo $text['description-paging_action_type']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr>\n";
        echo "<td class='vncellreq' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_extension']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <input class='formfld' type='text' name='paging_action_extension' maxlength='20' value='".escape($paging_action['paging_action_extension'])."' required='required' placeholder='*90'>\n";
        echo "<br />\n";
        echo $text['description-paging_action_extension']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr class='broadcast_only'>\n";
        echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_cancel_extension']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <input class='formfld' type='text' name='paging_action_cancel_extension' maxlength='20' value='".escape($paging_action['paging_action_cancel_extension'])."' placeholder='*91'>\n";
        echo "<br />\n";
        echo $text['description-paging_action_cancel_extension']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr>\n";
        echo "<td class='vncellreq' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-destinations']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <select class='formfld' id='paging_action_destination_mode' name='paging_action_destination_mode' onchange='paging_action_update_form();'>\n";
        echo "          <option value='selected' ".($paging_action['paging_action_destination_mode'] == 'selected' ? "selected='selected'" : '').">".$text['option-selected']."</option>\n";
        echo "          <option value='all' ".($paging_action['paging_action_destination_mode'] == 'all' ? "selected='selected'" : '').">".$text['option-all_registered']."</option>\n";
        echo "  </select>\n";
        echo "  <div id='destinations_all' style='display: none; margin-top: 6px;'>".$text['description-all_registered']."</div>\n";
        echo "  <div id='destinations_selected' style='margin-top: 8px;'>\n";
        echo "          <input class='formfld' type='text' style='min-width: 180px;' placeholder='".escape($text['label-filter'])."' oninput='paging_action_filter(this.value);' onkeydown=\"if (event.key == 'Enter') { event.preventDefault(); }\">\n";
        echo button::create(['type'=>'button','label'=>$text['button-select_all'],'collapse'=>'never','onclick'=>"paging_action_check(true);"]);
        echo button::create(['type'=>'button','label'=>$text['button-select_none'],'collapse'=>'never','onclick'=>"paging_action_check(false);"]);
        echo "          <span style='margin-left: 10px;'><span id='destination_count'>0</span> ".$text['label-selected_count']."</span>\n";
        echo "          <div id='destination_list' style='max-height: 260px; max-width: 480px; overflow-y: auto; margin: 8px 0; padding: 6px 10px; border: 1px solid rgba(128,128,128,0.35); border-radius: 4px;'>\n";
        foreach ($extensions as $extension) {
                $number = (string) $extension['extension'];
                $label = trim((string) ($extension['effective_caller_id_name'] ?: $extension['description']));
                echo "                  <label style='display: block; font-weight: normal; margin: 2px 0; cursor: pointer;'>";
                echo "<input type='checkbox' name='destination_extensions[]' value='".escape($number)."' onchange='paging_action_count();' ".(isset($selected_extensions[$number]) ? "checked='checked'" : '')."> ";
                echo escape($number).($label !== '' ? " &nbsp; ".escape($label) : '');
                echo "</label>\n";
        }
        echo "          </div>\n";
        echo "          ".$text['label-additional_destinations']."<br />\n";
        echo "          <input class='formfld' type='text' name='destination_additional' style='min-width: 300px;' value='".escape(implode(',', $additional_destinations))."'>\n";
        echo "          <br />\n";
        echo "          ".$text['description-additional_destinations']."\n";
        echo "  </div>\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr class='broadcast_only'>\n";
        echo "<td class='vncellreq' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-audio']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        if (permission_exists('paging_action_file')) {
                echo "  <select class='formfld' id='paging_action_audio_source' name='paging_action_audio_source' onchange='paging_action_update_form();'>\n";
                echo "          <option value='recording' ".($paging_action['paging_action_audio_source'] == 'recording' ? "selected='selected'" : '').">".$text['option-recording']."</option>\n";
                echo "          <option value='file' ".($paging_action['paging_action_audio_source'] == 'file' ? "selected='selected'" : '').">".$text['option-file']."</option>\n";
                echo "  </select>\n";
        }
        elseif ($paging_action['paging_action_audio_source'] == 'file') {
                //set by an administrator: shown, and kept unless a recording is chosen instead
                echo "  <input type='hidden' id='paging_action_audio_source' name='paging_action_audio_source' value='recording'>\n";
                echo "  ".escape($paging_action['paging_action_file'])."<br />\n";
        }
        else {
                echo "  <input type='hidden' id='paging_action_audio_source' name='paging_action_audio_source' value='recording'>\n";
        }
        echo "  <span id='audio_recording'>\n";
        echo "  <select class='formfld' name='paging_action_recording_uuid'>\n";
        echo "          <option value=''></option>\n";
        foreach ($recordings as $recording) {
                $selected = ($paging_action['paging_action_audio_source'] != 'file' && $paging_action['paging_action_recording_uuid'] == $recording['recording_uuid']) ? "selected='selected'" : '';
                echo "          <option value='".escape($recording['recording_uuid'])."' ".$selected.">".escape($recording['recording_name'] ?: $recording['recording_filename'])."</option>\n";
        }
        echo "  </select>\n";
        echo "  <br />\n";
        echo "  ".$text['description-audio']."\n";
        echo "  </span>\n";
        if (permission_exists('paging_action_file')) {
                echo "  <span id='audio_file' style='display: none;'>\n";
                echo "  <input class='formfld' type='text' name='paging_action_file' style='min-width: 420px;' maxlength='255' value='".escape($paging_action['paging_action_file'])."' placeholder='/var/lib/freeswitch/recordings/lockdown.wav'>\n";
                echo "  <br />\n";
                echo "  ".$text['description-paging_action_file']."\n";
                echo "  </span>\n";
        }
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr class='broadcast_only'>\n";
        echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_loops']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <input class='formfld' type='number' name='paging_action_loops' min='0' max='100000' step='1' value='".escape($paging_action['paging_action_loops'])."'>\n";
        echo "<br />\n";
        echo $text['description-paging_action_loops']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr class='broadcast_only'>\n";
        echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_persistent']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <select class='formfld' name='paging_action_persistent'>\n";
        echo "          <option value='false' ".($paging_action['paging_action_persistent'] != 'true' ? "selected='selected'" : '').">".$text['option-false']."</option>\n";
        echo "          <option value='true' ".($paging_action['paging_action_persistent'] == 'true' ? "selected='selected'" : '').">".$text['option-true']."</option>\n";
        echo "  </select>\n";
        echo "<br />\n";
        echo $text['description-paging_action_persistent']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr>\n";
        echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_timeout']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <input class='formfld' type='number' name='paging_action_timeout' min='0' max='604800' step='1' value='".escape($paging_action['paging_action_timeout'])."'>\n";
        echo "<br />\n";
        echo $text['description-paging_action_timeout']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr>\n";
        echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_skip_busy']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <select class='formfld' name='paging_action_skip_busy'>\n";
        echo "          <option value='false' ".($paging_action['paging_action_skip_busy'] != 'true' ? "selected='selected'" : '').">".$text['option-false']."</option>\n";
        echo "          <option value='true' ".($paging_action['paging_action_skip_busy'] == 'true' ? "selected='selected'" : '').">".$text['option-true']."</option>\n";
        echo "  </select>\n";
        echo "<br />\n";
        echo $text['description-paging_action_skip_busy']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr>\n";
        echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_pin_number']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <input class='formfld' type='text' name='paging_action_pin_number' maxlength='255' autocomplete='off' value='".escape($paging_action['paging_action_pin_number'])."'>\n";
        echo "<br />\n";
        echo $text['description-paging_action_pin_number']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        if (permission_exists('paging_action_caller_id')) {
                echo "<tr>\n";
                echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
                echo "  ".$text['label-paging_action_caller_id_name']."\n";
                echo "</td>\n";
                echo "<td class='vtable' align='left'>\n";
                echo "  <input class='formfld' type='text' name='paging_action_caller_id_name' maxlength='64' value='".escape($paging_action['paging_action_caller_id_name'])."'>\n";
                echo "<br />\n";
                echo $text['description-paging_action_caller_id_name']."\n";
                echo "</td>\n";
                echo "</tr>\n";

                echo "<tr>\n";
                echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
                echo "  ".$text['label-paging_action_caller_id_number']."\n";
                echo "</td>\n";
                echo "<td class='vtable' align='left'>\n";
                echo "  <input class='formfld' type='text' name='paging_action_caller_id_number' maxlength='32' value='".escape($paging_action['paging_action_caller_id_number'])."'>\n";
                echo "<br />\n";
                echo $text['description-paging_action_caller_id_number']."\n";
                echo "</td>\n";
                echo "</tr>\n";
        }

        echo "<tr>\n";
        echo "<td class='vncellreq' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_enabled']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        if ($input_toggle_style_switch) {
                echo "  <span class='switch'>\n";
        }
        echo "  <select class='formfld' id='paging_action_enabled' name='paging_action_enabled'>\n";
        echo "          <option value='true' ".($paging_action['paging_action_enabled'] == 'true' ? "selected='selected'" : '').">".$text['option-true']."</option>\n";
        echo "          <option value='false' ".($paging_action['paging_action_enabled'] != 'true' ? "selected='selected'" : '').">".$text['option-false']."</option>\n";
        echo "  </select>\n";
        if ($input_toggle_style_switch) {
                echo "          <span class='slider'></span>\n";
                echo "  </span>\n";
        }
        echo "<br />\n";
        echo $text['description-paging_action_enabled']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "<tr>\n";
        echo "<td class='vncell' valign='top' align='left' nowrap='nowrap'>\n";
        echo "  ".$text['label-paging_action_description']."\n";
        echo "</td>\n";
        echo "<td class='vtable' align='left'>\n";
        echo "  <input class='formfld' type='text' name='paging_action_description' maxlength='255' value='".escape($paging_action['paging_action_description'])."'>\n";
        echo "<br />\n";
        echo $text['description-paging_action_description']."\n";
        echo "</td>\n";
        echo "</tr>\n";

        echo "</table>\n";
        echo "</div>\n";
        echo "<br /><br />\n";

        if ($action == 'update') {
                echo "<input type='hidden' name='paging_action_uuid' value='".escape($paging_action_uuid)."'>\n";
        }
        echo "<input type='hidden' name='".$token['name']."' value='".$token['hash']."'>\n";

        echo "</form>\n";

        require_once "resources/footer.php";

?>
