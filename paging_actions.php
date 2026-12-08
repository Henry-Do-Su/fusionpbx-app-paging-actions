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
        require_once "resources/paging.php";

        if (!permission_exists('paging_action_view')) {
                echo "access denied";
                exit;
        }

        $language = new text;
        $text = $language->get();

        $list_row_edit_button = $settings->get('theme', 'list_row_edit_button', 'false');

        $page = is_numeric($_GET['page'] ?? '') ? (int) $_GET['page'] : 0;
        $order_by = preg_replace('#[^a-zA-Z0-9_\-]#', '', $_GET['order_by'] ?? '');
        $order = ($_GET['order'] ?? '') === 'desc' ? 'desc' : 'asc';
        $search = is_string($_GET['search'] ?? null) ? $_GET['search'] : '';
        $show = ($_GET['show'] ?? '') === 'all' && permission_exists('paging_action_all') ? 'all' : '';

        $url_params = [];
        if (!empty($page)) { $url_params['page'] = $page; }
        if (!empty($_GET['order_by'])) { $url_params['order_by'] = $order_by; }
        if (!empty($_GET['order'])) { $url_params['order'] = $order; }
        if (!empty($search)) { $url_params['search'] = $search; }
        if (!empty($show)) { $url_params['show'] = $show; }
        $query_string = http_build_query($url_params);

        if (!empty($_POST['paging_actions']) && is_array($_POST['paging_actions'])) {
                $action = $_POST['action'] ?? null;
                $paging_actions = $_POST['paging_actions'];
        }

        if (!empty($action) && !empty($paging_actions)) {

                //validate the token
                $token = new token;
                if (!$token->validate($_SERVER['PHP_SELF'])) {
                        message::add($text['message-invalid_token'], 'negative');
                        header('Location: paging_actions.php');
                        exit;
                }

                //the class checks the permission for each action
                $obj = new paging_actions(['database' => $database, 'settings' => $settings]);
                switch ($action) {
                        case 'start':
                                $obj->start($paging_actions);
                                break;
                        case 'stop':
                                $obj->stop($paging_actions);
                                break;
                        case 'copy':
                                $obj->copy($paging_actions);
                                break;
                        case 'toggle':
                                $obj->toggle($paging_actions);
                                break;
                        case 'delete':
                                $obj->delete($paging_actions);
                                break;
                }

                //redirect the user
                header('Location: paging_actions.php'.($query_string ? '?'.$query_string : ''));
                exit;
        }

        $sql_where = '';
        $parameters = [];
        if ($show == 'all') {
                $sql_where .= "where true ";
        }
        else {
                $sql_where .= "where a.domain_uuid = :domain_uuid ";
                $parameters['domain_uuid'] = $_SESSION['domain_uuid'];
        }
        if (!empty($search)) {
                $sql_where .= "and ( ";
                $sql_where .= " lower(a.paging_action_name) like :search ";
                $sql_where .= " or lower(a.paging_action_extension) like :search ";
                $sql_where .= " or lower(a.paging_action_cancel_extension) like :search ";
                $sql_where .= " or lower(a.paging_action_description) like :search ";
                $sql_where .= ") ";
                $parameters['search'] = '%'.strtolower($search).'%';
        }

        $sql = "select count(a.paging_action_uuid) from v_paging_actions as a ".$sql_where;
        $num_rows = $database->select($sql, $parameters, 'column');
        unset($sql);

        $rows_per_page = $settings->get('domain', 'paging', 50);
        list($paging_controls, $rows_per_page) = paging($num_rows, $query_string, $rows_per_page);
        list($paging_controls_mini, $rows_per_page) = paging($num_rows, $query_string, $rows_per_page, true);
        $offset = $rows_per_page * $page;

        $sql = "select ";
        $sql .= "a.paging_action_uuid, ";
        $sql .= "a.domain_uuid, ";
        $sql .= "d.domain_name, ";
        $sql .= "a.paging_action_name, ";
        $sql .= "a.paging_action_type, ";
        $sql .= "a.paging_action_extension, ";
        $sql .= "a.paging_action_cancel_extension, ";
        $sql .= "a.paging_action_destination_mode, ";
        $sql .= "a.paging_action_destinations, ";
        $sql .= "cast(a.paging_action_enabled as text), ";
        $sql .= "a.paging_action_description ";
        $sql .= "from v_paging_actions as a ";
        $sql .= "inner join v_domains as d on d.domain_uuid = a.domain_uuid ";
        $sql .= $sql_where;
        $sql .= order_by($order_by, $order, 'paging_action_name', 'asc');
        $sql .= limit_offset($rows_per_page, $offset);
        $rows = $database->select($sql, $parameters, 'all');
        unset($sql, $parameters);
        if (!is_array($rows)) { $rows = []; }

        $object = new token;
        $token = $object->create($_SERVER['PHP_SELF']);

        $document['title'] = $text['title-paging_actions'];
        require_once "resources/header.php";

        $can_control = permission_exists('paging_action_control');
        $can_edit = permission_exists('paging_action_edit');
        $show_checkbox = $can_control || $can_edit || permission_exists('paging_action_add') || permission_exists('paging_action_delete');

        echo "<script type='text/javascript'>\n";
        echo "  function paging_action_buttons() {\n";
        echo "          var checked = document.querySelectorAll(\"#form_list td.checkbox input[type='checkbox']:checked\").length > 0;\n";
        echo "          ['btn_start', 'btn_stop'].forEach(function(id) {\n";
        echo "                  var button = document.getElementById(id);\n";
        echo "                  if (button) { button.style.display = checked ? 'inline' : 'none'; }\n";
        echo "          });\n";
        echo "  }\n";
        echo "</script>\n";

        echo "<div class='action_bar' id='action_bar'>\n";
        echo "  <div class='heading'><b>".$text['title-paging_actions']."</b><div class='count'>".number_format((int) $num_rows)."</div></div>\n";
        echo "  <div class='actions'>\n";
        if ($can_control && $rows) {
                echo button::create(['type'=>'button','label'=>$text['button-start'],'icon'=>$settings->get('theme', 'button_icon_play', 'play'),'id'=>'btn_start','name'=>'btn_start','style'=>'display: none;','onclick'=>"modal_open('modal-start','btn_start_confirm');"]);
                echo button::create(['type'=>'button','label'=>$text['button-stop'],'icon'=>'stop','id'=>'btn_stop','name'=>'btn_stop','style'=>'display: none; margin-right: 15px;','onclick'=>"modal_open('modal-stop','btn_stop_confirm');"]);
        }
        if (permission_exists('paging_action_add')) {
                echo button::create(['type'=>'button','label'=>$text['button-add'],'icon'=>$settings->get('theme', 'button_icon_add'),'id'=>'btn_add','name'=>'btn_add','link'=>'paging_action_edit.php']);
        }
        if (permission_exists('paging_action_add') && $rows) {
                echo button::create(['type'=>'button','label'=>$text['button-copy'],'icon'=>$settings->get('theme', 'button_icon_copy'),'id'=>'btn_copy','name'=>'btn_copy','style'=>'display: none;','onclick'=>"modal_open('modal-copy','btn_copy_confirm');"]);
        }
        if ($can_edit && $rows) {
                echo button::create(['type'=>'button','label'=>$text['button-toggle'],'icon'=>$settings->get('theme', 'button_icon_toggle'),'id'=>'btn_toggle','name'=>'btn_toggle','style'=>'display: none;','onclick'=>"modal_open('modal-toggle','btn_toggle_confirm');"]);
        }
        if (permission_exists('paging_action_delete') && $rows) {
                echo button::create(['type'=>'button','label'=>$text['button-delete'],'icon'=>$settings->get('theme', 'button_icon_delete'),'id'=>'btn_delete','name'=>'btn_delete','style'=>'display: none;','onclick'=>"modal_open('modal-delete','btn_delete_confirm');"]);
        }
        echo "          <form id='form_search' class='inline' method='get'>\n";
        if (permission_exists('paging_action_all')) {
                if ($show == 'all') {
                        echo "          <input type='hidden' name='show' value='all'>\n";
                }
                else {
                        echo button::create(['type'=>'button','label'=>$text['button-show_all'] ?? 'Show All','icon'=>$settings->get('theme', 'button_icon_all'),'link'=>'?show=all']);
                }
        }
        echo "          <input type='text' class='txt list-search' name='search' id='search' value=\"".escape($search)."\" placeholder=\"".$text['label-search']."\">";
        echo button::create(['label'=>$text['button-search'],'icon'=>$settings->get('theme', 'button_icon_search'),'type'=>'submit','id'=>'btn_search']);
        if ($paging_controls_mini != '') {
                echo "  <span style='margin-left: 15px;'>".$paging_controls_mini."</span>\n";
        }
        echo "          </form>\n";
        echo "  </div>\n";
        echo "  <div style='clear: both;'></div>\n";
        echo "</div>\n";

        if ($can_control && $rows) {
                echo modal::create(['id'=>'modal-start','type'=>'general','message'=>$text['confirm-start'],'actions'=>button::create(['type'=>'button','label'=>$text['button-continue'],'icon'=>'check','id'=>'btn_start_confirm','style'=>'float: right; margin-left: 15px;','collapse'=>'never','onclick'=>"modal_close(); list_action_set('start'); list_form_submit('form_list');"])]);
                echo modal::create(['id'=>'modal-stop','type'=>'general','message'=>$text['confirm-stop'],'actions'=>button::create(['type'=>'button','label'=>$text['button-continue'],'icon'=>'check','id'=>'btn_stop_confirm','style'=>'float: right; margin-left: 15px;','collapse'=>'never','onclick'=>"modal_close(); list_action_set('stop'); list_form_submit('form_list');"])]);
        }
        if (permission_exists('paging_action_add') && $rows) {
                echo modal::create(['id'=>'modal-copy','type'=>'copy','actions'=>button::create(['type'=>'button','label'=>$text['button-continue'],'icon'=>'check','id'=>'btn_copy_confirm','style'=>'float: right; margin-left: 15px;','collapse'=>'never','onclick'=>"modal_close(); list_action_set('copy'); list_form_submit('form_list');"])]);
        }
        if ($can_edit && $rows) {
                echo modal::create(['id'=>'modal-toggle','type'=>'toggle','actions'=>button::create(['type'=>'button','label'=>$text['button-continue'],'icon'=>'check','id'=>'btn_toggle_confirm','style'=>'float: right; margin-left: 15px;','collapse'=>'never','onclick'=>"modal_close(); list_action_set('toggle'); list_form_submit('form_list');"])]);
        }
        if (permission_exists('paging_action_delete') && $rows) {
                echo modal::create(['id'=>'modal-delete','type'=>'delete','actions'=>button::create(['type'=>'button','label'=>$text['button-continue'],'icon'=>'check','id'=>'btn_delete_confirm','style'=>'float: right; margin-left: 15px;','collapse'=>'never','onclick'=>"modal_close(); list_action_set('delete'); list_form_submit('form_list');"])]);
        }

        echo $text['title_description-paging_actions']."\n";
        echo "<br /><br />\n";

        echo "<form id='form_list' method='post'>\n";
        echo "<input type='hidden' id='action' name='action' value=''>\n";

        echo "<div class='card'>\n";
        echo "<table class='list'>\n";
        echo "<tr class='list-header'>\n";
        if ($show_checkbox) {
                echo "  <th class='checkbox'>\n";
                echo "          <input type='checkbox' id='checkbox_all' name='checkbox_all' onclick='list_all_toggle(); checkbox_on_change(this); paging_action_buttons();' ".(empty($rows) ? "style='visibility: hidden;'" : '').">\n";
                echo "  </th>\n";
        }
        if ($show == 'all') {
                echo th_order_by('domain_name', $text['label-domain'] ?? 'Domain', $order_by, $order, null, null, $url_params);
        }
        echo th_order_by('paging_action_name', $text['label-paging_action_name'], $order_by, $order, null, null, $url_params);
        echo th_order_by('paging_action_type', $text['label-paging_action_type'], $order_by, $order, null, null, $url_params);
        echo th_order_by('paging_action_extension', $text['label-paging_action_extension'], $order_by, $order, null, null, $url_params);
        echo th_order_by('paging_action_cancel_extension', $text['label-paging_action_cancel_extension'], $order_by, $order, null, null, $url_params);
        echo "  <th>".$text['label-destinations']."</th>\n";
        echo "  <th>".$text['label-status']."</th>\n";
        echo th_order_by('paging_action_enabled', $text['label-enabled'], $order_by, $order, null, "class='center'", $url_params);
        echo "  <th class='hide-sm-dn'>".$text['label-paging_action_description']."</th>\n";
        if ($can_edit && $list_row_edit_button == 'true') {
                echo "  <td class='action-button'>&nbsp;</td>\n";
        }
        echo "</tr>\n";

        $x = 0;
        foreach ($rows as $row) {
                $list_row_url = '';
                if ($can_edit) {
                        $list_row_url = "paging_action_edit.php?id=".urlencode($row['paging_action_uuid']).($query_string ? '&'.$query_string : '');
                        if ($row['domain_uuid'] != $_SESSION['domain_uuid'] && permission_exists('domain_select')) {
                                $list_row_url .= '&domain_uuid='.urlencode($row['domain_uuid']).'&domain_change=true';
                        }
                }

                //what the switch says this action is doing right now
                $status = paging_actions::status($row['paging_action_uuid']);
                $status_label = $text['status-'.$status['state']] ?? '';
                if ($status['state'] == 'active') {
                        $status_label = "<b>".$status_label."</b> &nbsp; ".(int) $status['members']." / ".(int) $status['targets']." ".$text['label-phones'];
                        if ($status['started'] > 0) {
                                $status_label .= " &nbsp; ".escape(date('H:i:s', $status['started']));
                        }
                }

                //how many phones
                if ($row['paging_action_destination_mode'] == 'all') {
                        $destination_label = $text['label-all'];
                }
                else {
                        $destination_label = escape(strlen((string) $row['paging_action_destinations']) > 40 ? substr((string) $row['paging_action_destinations'], 0, 40).'…' : (string) $row['paging_action_destinations']);
                }

                echo "<tr class='list-row' href='".$list_row_url."'>\n";
                if ($show_checkbox) {
                        echo "  <td class='checkbox'>\n";
                        echo "          <input type='checkbox' name='paging_actions[$x][checked]' id='checkbox_".$x."' value='true' onclick=\"checkbox_on_change(this); paging_action_buttons(); if (!this.checked) { document.getElementById('checkbox_all').checked = false; }\">\n";
                        echo "          <input type='hidden' name='paging_actions[$x][uuid]' value='".escape($row['paging_action_uuid'])."' />\n";
                        echo "  </td>\n";
                }
                if ($show == 'all') {
                        echo "  <td>".escape($row['domain_name'])."</td>\n";
                }
                echo "  <td>\n";
                if ($can_edit) {
                        echo "  <a href='".$list_row_url."' title=\"".$text['button-edit']."\">".escape($row['paging_action_name'])."</a>\n";
                }
                else {
                        echo "  ".escape($row['paging_action_name']);
                }
                echo "  </td>\n";
                echo "  <td>".$text[$row['paging_action_type'] == 'page' ? 'option-page' : 'option-broadcast']."</td>\n";
                echo "  <td>".escape($row['paging_action_extension'])."&nbsp;</td>\n";
                echo "  <td>".escape($row['paging_action_cancel_extension'])."&nbsp;</td>\n";
                echo "  <td>".$destination_label."&nbsp;</td>\n";
                //a start or stop button on the row itself, so nothing has to be ticked first
                $row_button = '';
                if ($can_control) {
                        if (in_array($status['state'], ['active', 'stopping', 'stale'], true)) {
                                $row_button = button::create(['type'=>'button','label'=>$text['button-stop'],'icon'=>'stop','id'=>'btn_stop_'.$x,'style'=>'margin-left: 12px;','collapse'=>'never','onclick'=>"list_self_check('checkbox_".$x."'); paging_action_buttons(); modal_open('modal-stop','btn_stop_confirm');"]);
                        }
                        elseif ($row['paging_action_type'] != 'page' && $row['paging_action_enabled'] == 'true') {
                                $row_button = button::create(['type'=>'button','label'=>$text['button-start'],'icon'=>$settings->get('theme', 'button_icon_play', 'play'),'id'=>'btn_start_'.$x,'style'=>'margin-left: 12px;','collapse'=>'never','onclick'=>"list_self_check('checkbox_".$x."'); paging_action_buttons(); modal_open('modal-start','btn_start_confirm');"]);
                        }
                }
                echo "  <td class='no-link no-wrap'>".$status_label.$row_button."&nbsp;</td>\n";
                if ($can_edit) {
                        echo "  <td class='no-link center'>\n";
                        echo button::create(['type'=>'submit','class'=>'link','label'=>$text['label-'.$row['paging_action_enabled']],'title'=>$text['button-toggle'],'onclick'=>"list_self_check('checkbox_".$x."'); list_action_set('toggle'); list_form_submit('form_list')"]);
                }
                else {
                        echo "  <td class='center'>\n";
                        echo $text['label-'.$row['paging_action_enabled']];
                }
                echo "  </td>\n";
                echo "  <td class='description overflow hide-sm-dn'>".escape($row['paging_action_description'])."</td>\n";
                if ($can_edit && $list_row_edit_button == 'true') {
                        echo "  <td class='action-button'>\n";
                        echo button::create(['type'=>'button','title'=>$text['button-edit'],'icon'=>$settings->get('theme', 'button_icon_edit'),'link'=>$list_row_url]);
                        echo "  </td>\n";
                }
                echo "</tr>\n";
                $x++;
        }

        echo "</table>\n";
        echo "</div>\n";
        echo "<br />\n";
        echo "<div align='center'>".$paging_controls."</div>\n";
        echo "<input type='hidden' name='".$token['name']."' value='".$token['hash']."'>\n";
        echo "</form>\n";

        require_once "resources/footer.php";

?>
