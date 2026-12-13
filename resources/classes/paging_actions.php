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

/**
 * paging_actions class
 *
 * Everything that turns a row of v_paging_actions into something FreeSWITCH
 * can act on lives here, so that the edit page, the list page and the upgrade
 * (app_defaults.php) all produce exactly the same dialplans and payloads.
 */
class paging_actions {

        const APP_NAME = 'paging_actions';
        const APP_UUID = '6c9dfa95-6d8f-4b24-83a2-af8c1ee4e1c1';

        /** mod_hash realm shared with resources/scripts/app/paging_actions/resources/engine.lua */
        const REALM = 'paging_actions';

        /** script path, relative to the switch scripts directory */
        const SCRIPT = 'app/paging_actions/index.lua';

        /** a lock whose heartbeat is older than this belongs to a run that died (engine.lua STALE_SECONDS) */
        const STALE_SECONDS = 20;

        /** columns of v_paging_actions that are written by save() */
        const COLUMNS = [
                'paging_action_uuid', 'domain_uuid', 'dialplan_uuid', 'cancel_dialplan_uuid',
                'paging_action_name', 'paging_action_type', 'paging_action_extension',
                'paging_action_cancel_extension', 'paging_action_pin_number',
                'paging_action_destination_mode', 'paging_action_destinations',
                'paging_action_audio_source', 'paging_action_recording_uuid', 'paging_action_file',
                'paging_action_loops', 'paging_action_timeout', 'paging_action_persistent',
                'paging_action_skip_busy', 'paging_action_caller_id_name',
                'paging_action_caller_id_number', 'paging_action_enabled', 'paging_action_description',
        ];

        private $database;
        private $settings;
        private $location;

        /**
         * @param array $setting_array optional 'database' and 'settings' objects
         */
        public function __construct(array $setting_array = []) {
                $this->database = $setting_array['database'] ?? database::new();
                $this->settings = $setting_array['settings'] ?? new settings(['database' => $this->database, 'domain_uuid' => $_SESSION['domain_uuid'] ?? null]);
                $this->location = 'paging_actions.php';
        }

        //------------------------------------------------------------------
        // sanitising: every value below ends up inside a dialplan, an originate
        // string or an API command, so anything that could break out is removed
        //------------------------------------------------------------------

        /** a dial code may contain digits, * and # only */
        public static function sanitize_code($value): string {
                return (string) preg_replace('/[^0-9*#]/', '', (string) $value);
        }

        /** regular expression matching exactly one dial code */
        public static function code_expression($code): string {
                return '^'.str_replace('*', '\*', self::sanitize_code($code)).'$';
        }

        /** free text (names, caller id): mirrors sanitize_text() in engine.lua */
        public static function sanitize_text($value, int $max = 64): string {
                $value = (string) preg_replace('/[\x00-\x1F\x7F\'"`,{}|\\\\$\[\]<>;=]/', '', (string) $value);
                $value = trim($value);
                return substr($value, 0, $max);
        }

        /** numbers shown as caller id */
        public static function sanitize_number($value): string {
                return (string) preg_replace('/[^0-9A-Za-z*#+._]/', '', (string) $value);
        }

        /** comma separated PINs, digits only */
        public static function sanitize_pin($value): string {
                $pins = [];
                foreach (preg_split('/[\s,;]+/', (string) $value, -1, PREG_SPLIT_NO_EMPTY) as $pin) {
                        $pin = preg_replace('/\D/', '', $pin);
                        if ($pin !== '' && !in_array($pin, $pins, true)) {
                                $pins[] = $pin;
                        }
                }
                return implode(',', $pins);
        }

        /** "1001, 1005-1010 2000" becomes "1001,1005-1010,2000" */
        public static function sanitize_destinations($value): string {
                $clean = [];
                foreach (preg_split('/[\s,;]+/', (string) $value, -1, PREG_SPLIT_NO_EMPTY) as $token) {
                        $token = preg_replace('/[^0-9A-Za-z*#+._-]/', '', $token);
                        if ($token !== '' && !in_array($token, $clean, true)) {
                                $clean[] = $token;
                        }
                }
                return implode(',', $clean);
        }

        /**
         * The conference API splits its arguments on spaces, so the path of the
         * audio file must be a single plain token. Mirrors is_safe_file() in engine.lua.
         */
        public static function valid_file($path): bool {
                $path = (string) $path;
                return $path !== ''
                        && strpos($path, '..') === false
                        && preg_match('#^/[A-Za-z0-9._\-/@+]+$#', $path) === 1;
        }

        private static function is_true($value): bool {
                return $value === true || $value === 'true' || $value === 't' || $value === 1 || $value === '1';
        }

        private static function type_of(array $row): string {
                return ($row['paging_action_type'] ?? '') === 'page' ? 'page' : 'broadcast';
        }

        //------------------------------------------------------------------
        // from a database row to what the switch needs
        //------------------------------------------------------------------

        /**
         * Full path of the audio file for a recorded announcement, or '' when none is set.
         */
        public function audio_file(array $row, string $domain_name): string {
                if (($row['paging_action_audio_source'] ?? '') === 'file') {
                        return trim((string) ($row['paging_action_file'] ?? ''));
                }
                if (is_uuid($row['paging_action_recording_uuid'] ?? '')) {
                        $sql = "select recording_filename from v_recordings ";
                        $sql .= "where domain_uuid = :domain_uuid ";
                        $sql .= "and recording_uuid = :recording_uuid ";
                        $parameters['domain_uuid'] = $row['domain_uuid'];
                        $parameters['recording_uuid'] = $row['paging_action_recording_uuid'];
                        $filename = $this->database->select($sql, $parameters, 'column');
                        if (!empty($filename)) {
                                return rtrim((string) $this->settings->get('switch', 'recordings', '/var/lib/freeswitch/recordings'), '/').'/'.$domain_name.'/'.$filename;
                        }
                }
                return '';
        }

        /**
         * The variables the Lua engine reads. The dialplan sets each one as pa_<key>;
         * the GUI start button sends the same set as a payload. Keys match KEYS in engine.lua.
         *
         * @param string $mode 'start' or 'cancel'
         */
        public function variables(array $row, string $domain_name, string $mode = 'start'): array {
                $type = self::type_of($row);

                $variables = [];
                $variables['uuid'] = $row['paging_action_uuid'];
                $variables['mode'] = $mode === 'cancel' ? 'cancel' : 'start';
                $variables['type'] = $type;
                $variables['name'] = self::sanitize_text($row['paging_action_name'] ?? '');
                $variables['domain_name'] = $domain_name;
                $variables['pin'] = self::sanitize_pin($row['paging_action_pin_number'] ?? '');
                if ($mode === 'cancel') {
                        //a cancel code shared by several actions names every one of them
                        $uuids = array_values(array_filter((array) ($row['cancel_uuids'] ?? []), 'is_uuid'));
                        if (count($uuids) > 1) {
                                $variables['uuids'] = implode(',', $uuids);
                                //each action keeps its own PIN: "uuid:pin,pin;uuid:pin", only for those that have one
                                $pins = [];
                                foreach ((array) ($row['cancel_pins'] ?? []) as $uuid => $pin) {
                                        $pin = self::sanitize_pin($pin);
                                        if (is_uuid($uuid) && $pin !== '') {
                                                $pins[] = $uuid.':'.$pin;
                                        }
                                }
                                $variables['pin'] = '';
                                $variables['pins'] = implode(';', $pins);
                        }
                        return $variables;
                }

                $all = ($row['paging_action_destination_mode'] ?? '') === 'all';
                $variables['destination_mode'] = $all ? 'all' : 'selected';
                $variables['destinations'] = $all ? '' : self::sanitize_destinations($row['paging_action_destinations'] ?? '');
                if ($type === 'broadcast') {
                        $variables['file'] = $this->audio_file($row, $domain_name);
                        $variables['loops'] = (string) max(0, (int) ($row['paging_action_loops'] ?? 0));
                        $variables['persistent'] = self::is_true($row['paging_action_persistent'] ?? false) ? 'true' : 'false';
                }
                $variables['timeout'] = (string) max(0, (int) ($row['paging_action_timeout'] ?? 0));
                $variables['skip_busy'] = self::is_true($row['paging_action_skip_busy'] ?? false) ? 'true' : 'false';
                $variables['cid_name'] = self::sanitize_text($row['paging_action_caller_id_name'] ?? '');
                $variables['cid_number'] = self::sanitize_number($row['paging_action_caller_id_number'] ?? '');

                //behaviour that is the same for every action comes from the default settings
                $variables['profile'] = $type === 'page' ? 'page' : (string) preg_replace('/[^A-Za-z0-9_-]/', '', (string) $this->settings->get('paging_actions', 'conference_profile', 'paging_actions'));
                $variables['start_delay'] = (string) (int) $this->settings->get('paging_actions', 'start_delay', 2);
                $variables['retry_interval'] = (string) (int) $this->settings->get('paging_actions', 'retry_interval', 15);
                $variables['originate_timeout'] = (string) (int) $this->settings->get('paging_actions', 'originate_timeout', 20);
                $variables['originate_rate'] = (string) (int) $this->settings->get('paging_actions', 'originate_rate', 20);
                $variables['auto_answer'] = (string) preg_replace('/[^a-z_]/', '', (string) $this->settings->get('paging_actions', 'auto_answer', 'call_info'));
                $variables['alert_info'] = self::sanitize_text($this->settings->get('paging_actions', 'alert_info', 'Ring Answer'));

                return $variables;
        }

        /**
         * Dialplan XML for the start code or the cancel code of an action.
         */
        public function dialplan_xml(array $row, string $domain_name, string $mode, string $dialplan_uuid): string {
                $code = $mode === 'cancel' ? ($row['paging_action_cancel_extension'] ?? '') : ($row['paging_action_extension'] ?? '');
                $name = self::sanitize_text($row['paging_action_name'] ?? '').($mode === 'cancel' ? ' cancel' : '');

                $xml = "<extension name=\"".xml::sanitize($name)."\" continue=\"false\" uuid=\"".xml::sanitize($dialplan_uuid)."\">\n";
                $xml .= "       <condition field=\"destination_number\" expression=\"".xml::sanitize(self::code_expression($code))."\">\n";
                $secrets = [];
                foreach ($this->variables($row, $domain_name, $mode) as $key => $value) {
                        if ($value === '' || $value === null) { continue; }
                        if ($key === 'pin' || $key === 'pins') { $secrets[$key] = $value; continue; }
                        $xml .= "               <action application=\"set\" data=\"pa_".$key."=".xml::sanitize($value)."\"/>\n";
                }
                if (!empty($secrets)) {
                        //PINs are set last, with the application log switched off around them, and the
                        //Lua script removes the variables as soon as it has read them: this keeps PINs
                        //out of the call detail record of whoever dials the code
                        $xml .= "               <action application=\"set\" data=\"disable_app_log=true\"/>\n";
                        foreach ($secrets as $key => $value) {
                                $xml .= "               <action application=\"set\" data=\"pa_".$key."=".xml::sanitize($value)."\"/>\n";
                        }
                        $xml .= "               <action application=\"set\" data=\"disable_app_log=false\"/>\n";
                }
                $xml .= "               <action application=\"lua\" data=\"".self::SCRIPT."\"/>\n";
                $xml .= "       </condition>\n";
                $xml .= "</extension>\n";
                return $xml;
        }

        /**
         * Payload for "luarun app/paging_actions/index.lua run|cancel <payload>".
         * A single token without spaces: key=value pairs, percent encoded.
         */
        public function payload(array $row, string $domain_name, string $mode = 'start'): string {
                $variables = $this->variables($row, $domain_name, $mode);
                unset($variables['pin'], $variables['mode']);
                $variables['domain_uuid'] = $row['domain_uuid'] ?? '';
                $variables['source'] = 'gui';
                $variables = array_filter($variables, function ($value) { return $value !== '' && $value !== null; });
                return http_build_query($variables, '', '&', PHP_QUERY_RFC3986);
        }

        //------------------------------------------------------------------
        // saving
        //------------------------------------------------------------------

        /**
         * Save an action together with its start and cancel dialplans.
         * The row must already be validated; uuids are generated when missing.
         *
         * @return array the row as saved (with its uuids)
         */
        public function save(array $row, string $domain_name, bool $sync = true): array {
                $type = self::type_of($row);
                $enabled = self::is_true($row['paging_action_enabled'] ?? true) ? 'true' : 'false';
                $order = (int) $this->settings->get('paging_actions', 'dialplan_order', 200);

                if (!is_uuid($row['paging_action_uuid'] ?? '')) { $row['paging_action_uuid'] = uuid(); }
                if (!is_uuid($row['dialplan_uuid'] ?? '')) { $row['dialplan_uuid'] = uuid(); }

                //a cancel code only exists for recorded announcements: a live page ends when the caller hangs up.
                //its dialplan belongs to the code, not to this action (see sync_cancel), so only the link is kept here
                $row['paging_action_cancel_extension'] = $type === 'broadcast' ? self::sanitize_code($row['paging_action_cancel_extension'] ?? '') : '';
                if ($row['paging_action_cancel_extension'] === '' || !is_uuid($row['cancel_dialplan_uuid'] ?? '')) {
                        $row['cancel_dialplan_uuid'] = null;
                }

                //store values in one consistent form, whatever the caller passed in
                $row['paging_action_extension'] = self::sanitize_code($row['paging_action_extension'] ?? '');
                $row['paging_action_pin_number'] = self::sanitize_pin($row['paging_action_pin_number'] ?? '');
                $row['paging_action_destination_mode'] = ($row['paging_action_destination_mode'] ?? '') === 'all' ? 'all' : 'selected';
                $row['paging_action_destinations'] = self::sanitize_destinations($row['paging_action_destinations'] ?? '');
                $row['paging_action_audio_source'] = ($row['paging_action_audio_source'] ?? '') === 'file' ? 'file' : 'recording';
                if ($row['paging_action_audio_source'] === 'file') {
                        $row['paging_action_recording_uuid'] = null;
                }
                else {
                        $row['paging_action_file'] = '';
                }
                $row['paging_action_loops'] = max(0, (int) ($row['paging_action_loops'] ?? 0));
                $row['paging_action_timeout'] = max(0, (int) ($row['paging_action_timeout'] ?? 0));
                $row['paging_action_persistent'] = self::is_true($row['paging_action_persistent'] ?? false) ? 'true' : 'false';
                $row['paging_action_skip_busy'] = self::is_true($row['paging_action_skip_busy'] ?? false) ? 'true' : 'false';
                $row['paging_action_caller_id_name'] = self::sanitize_text($row['paging_action_caller_id_name'] ?? '');
                $row['paging_action_caller_id_number'] = self::sanitize_number($row['paging_action_caller_id_number'] ?? '');

                //the action
                foreach (self::COLUMNS as $column) {
                        if (array_key_exists($column, $row)) {
                                $array['paging_actions'][0][$column] = $row[$column];
                        }
                }
                $array['paging_actions'][0]['paging_action_type'] = $type;
                $array['paging_actions'][0]['paging_action_enabled'] = $enabled;
                if (!is_uuid($row['paging_action_recording_uuid'] ?? '')) {
                        $array['paging_actions'][0]['paging_action_recording_uuid'] = null;
                }

                //the dialplan of the start code
                $array['dialplans'][0]['dialplan_uuid'] = $row['dialplan_uuid'];
                $array['dialplans'][0]['domain_uuid'] = $row['domain_uuid'];
                $array['dialplans'][0]['app_uuid'] = self::APP_UUID;
                $array['dialplans'][0]['dialplan_name'] = self::sanitize_text($row['paging_action_name'] ?? '');
                $array['dialplans'][0]['dialplan_number'] = $row['paging_action_extension'];
                $array['dialplans'][0]['dialplan_context'] = $domain_name;
                $array['dialplans'][0]['dialplan_continue'] = 'false';
                $array['dialplans'][0]['dialplan_xml'] = $this->dialplan_xml($row, $domain_name, 'start', $row['dialplan_uuid']);
                $array['dialplans'][0]['dialplan_order'] = $order;
                $array['dialplans'][0]['dialplan_enabled'] = $enabled;
                $array['dialplans'][0]['dialplan_description'] = $row['paging_action_description'] ?? '';

                //save, with the permissions needed for the dialplans
                $p = permissions::new();
                $temporary = ['paging_action_add', 'paging_action_edit', 'dialplan_add', 'dialplan_edit'];
                foreach ($temporary as $permission) { $p->add($permission, 'temp'); }
                $this->database->save($array);
                unset($array);
                foreach ($temporary as $permission) { $p->delete($permission, 'temp'); }

                //the cancel codes of the domain
                if ($sync) {
                        $links = $this->sync_cancel((string) $row['domain_uuid'], $domain_name);
                        $row['cancel_dialplan_uuid'] = $links[$row['paging_action_uuid']] ?? null;
                }

                $this->clear_cache($domain_name);
                return $row;
        }

        /**
         * Write the cancel dialplans of one domain: one per cancel code, however many
         * recorded announcements use that code. Dialling the code stops whichever of
         * them are running. Also removes dialplans of this app that no action refers
         * to any more (a cancel code that was changed or removed, a deleted action).
         *
         * A disabled action is left out of the list; the dialplan is disabled when
         * every action behind the code is disabled. Each action keeps its own PIN:
         * an action without one is stopped without a prompt, and a PIN stops only
         * the actions it belongs to.
         *
         * @return array paging_action_uuid => cancel dialplan uuid (or null)
         */
        public function sync_cancel(string $domain_uuid, string $domain_name): array {
                if (!is_uuid($domain_uuid)) { return []; }
                $order = (int) $this->settings->get('paging_actions', 'dialplan_order', 200);

                $sql = "select paging_action_uuid, paging_action_name, paging_action_type, paging_action_cancel_extension, ";
                $sql .= "paging_action_pin_number, paging_action_enabled, paging_action_description, cancel_dialplan_uuid ";
                $sql .= "from v_paging_actions ";
                $sql .= "where domain_uuid = :domain_uuid ";
                $sql .= "order by paging_action_name asc, paging_action_uuid asc ";
                $parameters['domain_uuid'] = $domain_uuid;
                $actions = $this->database->select($sql, $parameters, 'all');
                unset($sql, $parameters);
                if (!is_array($actions)) { $actions = []; }

                //group the recorded announcements by cancel code
                $groups = [];
                $links = [];
                foreach ($actions as $action) {
                        $links[$action['paging_action_uuid']] = null;
                        $code = self::type_of($action) === 'broadcast' ? self::sanitize_code($action['paging_action_cancel_extension'] ?? '') : '';
                        if ($code !== '') {
                                $groups[$code][] = $action;
                        }
                }

                //one dialplan per code
                $array = [];
                $claimed = [];
                $x = 0;
                foreach ($groups as $code => $members) {
                        $code = (string) $code;
                        //keep a dialplan the code already has
                        $dialplan_uuid = null;
                        foreach ($members as $member) {
                                $candidate = $member['cancel_dialplan_uuid'] ?? '';
                                if (is_uuid($candidate) && !isset($claimed[$candidate])) {
                                        $dialplan_uuid = $candidate;
                                        break;
                                }
                        }
                        if ($dialplan_uuid === null) { $dialplan_uuid = uuid(); }
                        $claimed[$dialplan_uuid] = true;

                        $enabled = array_values(array_filter($members, function ($member) { return self::is_true($member['paging_action_enabled']); }));
                        $listed = !empty($enabled) ? $enabled : $members;
                        $shared = count($listed) > 1;
                        //each action keeps its own PIN on the cancel code
                        $pins = [];
                        foreach ($listed as $member) {
                                $pins[$member['paging_action_uuid']] = $member['paging_action_pin_number'] ?? '';
                        }
                        $cancel_row = [
                                'paging_action_uuid' => $listed[0]['paging_action_uuid'],
                                'paging_action_type' => 'broadcast',
                                'paging_action_name' => $shared ? 'Paging actions' : ($listed[0]['paging_action_name'] ?? ''),
                                'paging_action_cancel_extension' => $code,
                                'paging_action_pin_number' => $shared ? '' : ($listed[0]['paging_action_pin_number'] ?? ''),
                                'cancel_uuids' => array_column($listed, 'paging_action_uuid'),
                                'cancel_pins' => $pins,
                        ];
                        $names = [];
                        foreach ($listed as $member) {
                                $names[] = self::sanitize_text($member['paging_action_name'] ?? '');
                        }

                        $array['dialplans'][$x]['dialplan_uuid'] = $dialplan_uuid;
                        $array['dialplans'][$x]['domain_uuid'] = $domain_uuid;
                        $array['dialplans'][$x]['app_uuid'] = self::APP_UUID;
                        $array['dialplans'][$x]['dialplan_name'] = self::sanitize_text($cancel_row['paging_action_name']).' cancel';
                        $array['dialplans'][$x]['dialplan_number'] = $code;
                        $array['dialplans'][$x]['dialplan_context'] = $domain_name;
                        $array['dialplans'][$x]['dialplan_continue'] = 'false';
                        $array['dialplans'][$x]['dialplan_xml'] = $this->dialplan_xml($cancel_row, $domain_name, 'cancel', $dialplan_uuid);
                        $array['dialplans'][$x]['dialplan_order'] = $order;
                        $array['dialplans'][$x]['dialplan_enabled'] = !empty($enabled) ? 'true' : 'false';
                        $array['dialplans'][$x]['dialplan_description'] = $shared ? 'Stops: '.implode(', ', $names) : ($listed[0]['paging_action_description'] ?? '');
                        $x++;

                        foreach ($members as $member) {
                                $links[$member['paging_action_uuid']] = $dialplan_uuid;
                        }
                }

                //point each action at the dialplan of its cancel code
                $y = 0;
                foreach ($actions as $action) {
                        $current = is_uuid($action['cancel_dialplan_uuid'] ?? '') ? $action['cancel_dialplan_uuid'] : null;
                        if ($current !== $links[$action['paging_action_uuid']]) {
                                $array['paging_actions'][$y]['paging_action_uuid'] = $action['paging_action_uuid'];
                                $array['paging_actions'][$y]['domain_uuid'] = $domain_uuid;
                                $array['paging_actions'][$y]['cancel_dialplan_uuid'] = $links[$action['paging_action_uuid']];
                                $y++;
                        }
                }

                if (!empty($array)) {
                        $p = permissions::new();
                        $temporary = ['paging_action_edit', 'dialplan_add', 'dialplan_edit'];
                        foreach ($temporary as $permission) { $p->add($permission, 'temp'); }
                        $this->database->save($array);
                        unset($array);
                        foreach ($temporary as $permission) { $p->delete($permission, 'temp'); }
                }

                //dialplans of this app, in this domain, that no action refers to any more
                $sql = "select dialplan_uuid from v_dialplans ";
                $sql .= "where domain_uuid = :domain_uuid ";
                $sql .= "and app_uuid = :app_uuid ";
                $sql .= "and dialplan_uuid not in (select dialplan_uuid from v_paging_actions where domain_uuid = :domain_uuid and dialplan_uuid is not null) ";
                $sql .= "and dialplan_uuid not in (select cancel_dialplan_uuid from v_paging_actions where domain_uuid = :domain_uuid and cancel_dialplan_uuid is not null) ";
                $parameters['domain_uuid'] = $domain_uuid;
                $parameters['app_uuid'] = self::APP_UUID;
                $orphans = $this->database->select($sql, $parameters, 'all');
                unset($sql, $parameters);
                if (is_array($orphans) && !empty($orphans)) {
                        $this->delete_dialplans(array_column($orphans, 'dialplan_uuid'));
                }

                $this->clear_cache($domain_name);
                return $links;
        }

        private function delete_dialplans(array $dialplan_uuids): void {
                $x = 0;
                foreach ($dialplan_uuids as $dialplan_uuid) {
                        if (!is_uuid($dialplan_uuid)) { continue; }
                        $array['dialplan_details'][$x]['dialplan_uuid'] = $dialplan_uuid;
                        $array['dialplans'][$x]['dialplan_uuid'] = $dialplan_uuid;
                        $x++;
                }
                if (empty($array)) { return; }
                $p = permissions::new();
                $p->add('dialplan_delete', 'temp');
                $p->add('dialplan_detail_delete', 'temp');
                $this->database->delete($array);
                $p->delete('dialplan_delete', 'temp');
                $p->delete('dialplan_detail_delete', 'temp');
        }

        private function clear_cache(string $domain_name): void {
                $_SESSION["reload_xml"] = true;
                $cache = new cache;
                $cache->delete("dialplan:".$domain_name);
        }

        /**
         * Things worth telling the person saving an action: codes already used by
         * another dialplan in the domain (the lower dialplan order wins, so the
         * action might never be reached).
         *
         * @return array list of "code (dialplan name)" strings
         */
        public function conflicts(array $row): array {
                $codes = array_filter([
                        self::sanitize_code($row['paging_action_extension'] ?? ''),
                        self::sanitize_code($row['paging_action_cancel_extension'] ?? ''),
                ]);
                $found = [];
                foreach ($codes as $code) {
                        $sql = "select dialplan_name from v_dialplans ";
                        $sql .= "where (domain_uuid = :domain_uuid or domain_uuid is null) ";
                        $sql .= "and dialplan_number = :code ";
                        $sql .= "and dialplan_enabled = true ";
                        $sql .= "and (app_uuid is null or app_uuid <> :app_uuid) ";
                        $parameters['domain_uuid'] = $row['domain_uuid'];
                        $parameters['code'] = $code;
                        $parameters['app_uuid'] = self::APP_UUID;
                        $rows = $this->database->select($sql, $parameters, 'all');
                        unset($sql, $parameters);
                        if (is_array($rows)) {
                                foreach ($rows as $dialplan) {
                                        $found[] = $code.' ('.$dialplan['dialplan_name'].')';
                                }
                        }
                }
                return $found;
        }

        /**
         * True when the code cannot be given to an action because another enabled
         * action in the domain already answers it.
         *
         * A start code must be the only thing on its number. A cancel code may be
         * shared with the cancel codes of other recorded announcements (dialling it
         * stops whichever are running) but never with a start code.
         *
         * @param string $use 'start' or 'cancel': how the action being saved wants to use the code
         */
        public function code_in_use(string $domain_uuid, string $code, ?string $except_uuid = null, string $use = 'start'): bool {
                $sql = "select count(*) from v_paging_actions ";
                $sql .= "where domain_uuid = :domain_uuid ";
                $sql .= "and paging_action_enabled = 'true' ";
                if ($use === 'cancel') {
                        $sql .= "and paging_action_extension = :code ";
                }
                else {
                        $sql .= "and (paging_action_extension = :code or (paging_action_type <> 'page' and paging_action_cancel_extension = :code)) ";
                }
                $parameters['domain_uuid'] = $domain_uuid;
                $parameters['code'] = $code;
                if (is_uuid($except_uuid)) {
                        $sql .= "and paging_action_uuid <> :except_uuid ";
                        $parameters['except_uuid'] = $except_uuid;
                }
                return (int) $this->database->select($sql, $parameters, 'column') > 0;
        }

        /**
         * The codes of an action that another enabled action already answers.
         * Checked whenever an action is enabled, from the edit page or the Toggle button.
         *
         * @return array list of codes, empty when the action can be enabled
         */
        public function clashes(array $row): array {
                $found = [];
                $start = self::sanitize_code($row['paging_action_extension'] ?? '');
                $cancel = self::type_of($row) === 'broadcast' ? self::sanitize_code($row['paging_action_cancel_extension'] ?? '') : '';
                if ($start !== '' && $this->code_in_use((string) $row['domain_uuid'], $start, $row['paging_action_uuid'] ?? null, 'start')) {
                        $found[] = $start;
                }
                if ($cancel !== '' && $this->code_in_use((string) $row['domain_uuid'], $cancel, $row['paging_action_uuid'] ?? null, 'cancel')) {
                        $found[] = $cancel;
                }
                return $found;
        }

        /**
         * Names of the other enabled recorded announcements that share this action's cancel code.
         */
        public function cancel_sharers(array $row): array {
                $code = self::type_of($row) === 'broadcast' ? self::sanitize_code($row['paging_action_cancel_extension'] ?? '') : '';
                if ($code === '' || !is_uuid($row['paging_action_uuid'] ?? '')) {
                        return [];
                }
                $sql = "select paging_action_name from v_paging_actions ";
                $sql .= "where domain_uuid = :domain_uuid ";
                $sql .= "and paging_action_type <> 'page' ";
                $sql .= "and paging_action_cancel_extension = :code ";
                $sql .= "and paging_action_enabled = 'true' ";
                $sql .= "and paging_action_uuid <> :except_uuid ";
                $sql .= "order by paging_action_name asc ";
                $parameters['domain_uuid'] = $row['domain_uuid'];
                $parameters['code'] = $code;
                $parameters['except_uuid'] = $row['paging_action_uuid'];
                $rows = $this->database->select($sql, $parameters, 'all');
                return is_array($rows) ? array_column($rows, 'paging_action_name') : [];
        }

        //------------------------------------------------------------------
        // talking to the switch
        //------------------------------------------------------------------

        /**
         * What an action is doing right now, read from the lock the Lua engine keeps in mod_hash.
         *
         * @return array ['state' => unknown|idle|active|stopping|stale, 'started' => int, 'members' => int, 'targets' => int]
         */
        public static function status(string $paging_action_uuid): array {
                $result = ['state' => 'unknown', 'started' => 0, 'members' => 0, 'targets' => 0];
                if (!is_uuid($paging_action_uuid)) {
                        return $result;
                }
                $value = event_socket::api('hash select/'.self::REALM.'/'.$paging_action_uuid);
                if (!is_string($value)) {
                        return $result; //no event socket connection
                }
                $value = trim($value);
                if (substr($value, 0, 4) === '-ERR' || substr($value, 0, 4) === '-USA') {
                        //mod_hash is not loaded: the engine falls back to global variables
                        $value = event_socket::api('global_getvar '.self::REALM.'_'.$paging_action_uuid);
                        $value = is_string($value) ? trim($value) : '';
                }
                $parts = explode('|', $value);
                if (count($parts) !== 6) {
                        $result['state'] = 'idle';
                        return $result;
                }
                $result['started'] = (int) $parts[1];
                $result['members'] = (int) $parts[3];
                $result['targets'] = (int) $parts[4];
                if ((time() - (int) $parts[2]) > self::STALE_SECONDS) {
                        $result['state'] = 'stale';
                }
                else {
                        $result['state'] = $parts[5] === 'stopping' ? 'stopping' : 'active';
                }
                return $result;
        }

        private function rows(array $records, bool $all_domains = false): array {
                $uuids = [];
                foreach ($records as $record) {
                        if (!empty($record['checked']) && $record['checked'] == 'true' && is_uuid($record['uuid'] ?? '')) {
                                $uuids[] = $record['uuid'];
                        }
                }
                if (empty($uuids)) {
                        return [];
                }
                $sql = "select a.*, d.domain_name from v_paging_actions as a ";
                $sql .= "inner join v_domains as d on d.domain_uuid = a.domain_uuid ";
                $sql .= "where a.paging_action_uuid in (";
                foreach ($uuids as $x => $uuid) {
                        $sql .= ($x > 0 ? ", " : "").":uuid_".$x;
                        $parameters['uuid_'.$x] = $uuid;
                }
                $sql .= ") ";
                if (!$all_domains) {
                        $sql .= "and a.domain_uuid = :domain_uuid ";
                        $parameters['domain_uuid'] = $_SESSION['domain_uuid'];
                }
                $rows = $this->database->select($sql, $parameters, 'all');
                return is_array($rows) ? $rows : [];
        }

        private function validate_token(array $text): void {
                $token = new token;
                if (!$token->validate($_SERVER['PHP_SELF'])) {
                        message::add($text['message-invalid_token'], 'negative');
                        header('Location: '.$this->location);
                        exit;
                }
        }

        /**
         * Start the checked recorded announcements from the GUI.
         * A live page needs someone to speak, so it can only be started from a phone.
         */
        public function start(array $records): void {
                if (!permission_exists('paging_action_control')) { return; }
                $language = new text;
                $text = $language->get();
                $this->validate_token($text);

                $started = 0;
                foreach ($this->rows($records, permission_exists('paging_action_all')) as $row) {
                        if (self::type_of($row) !== 'broadcast' || !self::is_true($row['paging_action_enabled'])) {
                                continue;
                        }
                        $settings = new settings(['database' => $this->database, 'domain_uuid' => $row['domain_uuid']]);
                        $obj = new paging_actions(['database' => $this->database, 'settings' => $settings]);
                        $payload = $obj->payload($row, $row['domain_name'], 'start');
                        $reply = event_socket::api('luarun '.self::SCRIPT.' run '.$payload);
                        if (is_string($reply) && strpos($reply, '+OK') !== false) {
                                $started++;
                        }
                }
                if ($started > 0) {
                        usleep(700000); //let the controller take its lock so the list shows the new state
                        message::add($text['message-started']);
                }
                else {
                        message::add($text['message-not_started'], 'negative');
                }
        }

        /**
         * Stop the checked actions from the GUI. Harmless when nothing is running.
         */
        public function stop(array $records): void {
                if (!permission_exists('paging_action_control')) { return; }
                $language = new text;
                $text = $language->get();
                $this->validate_token($text);

                $stopped = 0;
                foreach ($this->rows($records, permission_exists('paging_action_all')) as $row) {
                        if ($this->cancel_row($row)) { $stopped++; }
                }
                if ($stopped > 0) {
                        usleep(700000);
                        message::add($text['message-stopped']);
                }
        }

        private function cancel_row(array $row): bool {
                $payload = http_build_query([
                        'uuid' => $row['paging_action_uuid'],
                        'domain_name' => $row['domain_name'],
                        'source' => 'gui',
                ], '', '&', PHP_QUERY_RFC3986);
                $reply = event_socket::api('luarun '.self::SCRIPT.' cancel '.$payload);
                return is_string($reply) && strpos($reply, '+OK') !== false;
        }

        //------------------------------------------------------------------
        // list actions
        //------------------------------------------------------------------

        /**
         * Delete the checked actions and their dialplans. Anything still running is stopped first.
         */
        public function delete(array $records): void {
                if (!permission_exists('paging_action_delete')) { return; }
                $language = new text;
                $text = $language->get();
                $this->validate_token($text);

                $rows = $this->rows($records, permission_exists('paging_action_all'));
                if (empty($rows)) { return; }

                $dialplan_uuids = [];
                $domains = [];
                foreach ($rows as $x => $row) {
                        $this->cancel_row($row);
                        $array['paging_actions'][$x]['paging_action_uuid'] = $row['paging_action_uuid'];
                        $dialplan_uuids[] = $row['dialplan_uuid'];
                        $domains[$row['domain_uuid']] = $row['domain_name'];
                }
                $p = permissions::new();
                $p->add('paging_action_delete', 'temp');
                $this->database->delete($array);
                $p->delete('paging_action_delete', 'temp');
                unset($array);

                $this->delete_dialplans($dialplan_uuids);
                //a cancel code may be shared with actions that stay: rewrite the cancel dialplans of each domain
                foreach ($domains as $domain_uuid => $domain_name) {
                        $settings = new settings(['database' => $this->database, 'domain_uuid' => $domain_uuid]);
                        $obj = new paging_actions(['database' => $this->database, 'settings' => $settings]);
                        $obj->sync_cancel($domain_uuid, $domain_name);
                }
                message::add($text['message-delete']);
        }

        /**
         * Enable or disable the checked actions (and their dialplans).
         */
        public function toggle(array $records): void {
                if (!permission_exists('paging_action_edit')) { return; }
                $language = new text;
                $text = $language->get();
                $this->validate_token($text);

                $rows = $this->rows($records, permission_exists('paging_action_all'));
                $toggled = 0;
                foreach ($rows as $row) {
                        $domain_name = $row['domain_name'];
                        unset($row['domain_name']);
                        $row['paging_action_enabled'] = self::is_true($row['paging_action_enabled']) ? 'false' : 'true';
                        if ($row['paging_action_enabled'] === 'false') {
                                $this->cancel_row($row + ['domain_name' => $domain_name]);
                        }
                        else {
                                //a copy keeps the codes of the original: it cannot be enabled until it has its own
                                $clashes = $this->clashes($row);
                                if (!empty($clashes)) {
                                        message::add(escape($row['paging_action_name']).": ".$text['message-not_enabled']." ".escape(implode(', ', $clashes)), 'negative', 10000);
                                        continue;
                                }
                        }
                        $settings = new settings(['database' => $this->database, 'domain_uuid' => $row['domain_uuid']]);
                        $obj = new paging_actions(['database' => $this->database, 'settings' => $settings]);
                        $obj->save($row, $domain_name);
                        $toggled++;
                }
                if ($toggled > 0) {
                        message::add($text['message-toggle']);
                }
        }

        /**
         * Copy the checked actions. The copy keeps the same codes, so it is created
         * disabled: give it its own codes, then enable it.
         */
        public function copy(array $records): void {
                if (!permission_exists('paging_action_add')) { return; }
                $language = new text;
                $text = $language->get();
                $this->validate_token($text);

                $rows = $this->rows($records);
                foreach ($rows as $row) {
                        $domain_name = $row['domain_name'];
                        unset($row['domain_name']);
                        $row['paging_action_uuid'] = uuid();
                        $row['dialplan_uuid'] = uuid();
                        $row['cancel_dialplan_uuid'] = null;
                        $row['paging_action_enabled'] = 'false';
                        $row['paging_action_description'] = trim(($row['paging_action_description'] ?? '').' ('.$text['label-copy'].')');
                        $this->save($row, $domain_name);
                }
                if (!empty($rows)) {
                        message::add($text['message-copy']);
                }
        }

        /**
         * Regenerate the dialplans of every action in every domain. Run by
         * app_defaults.php so that Upgrade > App Defaults applies changed default
         * settings and any change to the dialplan format made by a new version.
         *
         * @return int number of actions rebuilt
         */
        public function rebuild(): int {
                $sql = "select a.*, d.domain_name from v_paging_actions as a ";
                $sql .= "inner join v_domains as d on d.domain_uuid = a.domain_uuid ";
                $rows = $this->database->select($sql, null, 'all');
                if (!is_array($rows)) {
                        return 0;
                }
                $domains = [];
                foreach ($rows as $row) {
                        $domain_name = $row['domain_name'];
                        unset($row['domain_name']);
                        $settings = new settings(['database' => $this->database, 'domain_uuid' => $row['domain_uuid']]);
                        $obj = new paging_actions(['database' => $this->database, 'settings' => $settings]);
                        $obj->save($row, $domain_name, false);
                        $domains[$row['domain_uuid']] = $domain_name;
                }
                //the cancel dialplans, once per domain
                foreach ($domains as $domain_uuid => $domain_name) {
                        $settings = new settings(['database' => $this->database, 'domain_uuid' => $domain_uuid]);
                        $obj = new paging_actions(['database' => $this->database, 'settings' => $settings]);
                        $obj->sync_cancel($domain_uuid, $domain_name);
                }
                return count($rows);
        }

}

?>
