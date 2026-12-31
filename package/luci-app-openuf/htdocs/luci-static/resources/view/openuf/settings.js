'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require rpc';
'require dom';

const callPresets = rpc.declare({
	object: 'luci.openuf',
	method: 'listPresets'
});

const callStatus = rpc.declare({
	object: 'luci.openuf',
	method: 'getStatus'
});

const callDiscover = rpc.declare({
	object: 'luci.openuf',
	method: 'discover'
});

const callExport = rpc.declare({
	object: 'luci.openuf',
	method: 'exportPreset'
});

const callConvertState = rpc.declare({
	object: 'luci.openuf',
	method: 'getConvertState'
});

const callConvert = rpc.declare({
	object: 'luci.openuf',
	method: 'convert',
	params: [ 'address', 'gateway', 'dns', 'keep_wan_socket' ]
});

// lua-cjson encodes an empty Lua table as {}, so an empty list from the
// probe arrives as an object.
function arr(v) {
	return Array.isArray(v) ? v : [];
}

// A tarball install (setup.sh / install.sh) has no /etc/config/openuf. The
// first save here creates it, and from then on it is the configuration -- so
// the form starts from what the daemon currently runs with, read off the
// probe, and the first save changes nothing but the source.
function seedFromStatus(status) {
	const mm = status.modelmap || {}, id = status.identity || {}, c = status.config || {};
	uci.add('openuf', 'openuf', 'main');
	uci.set('openuf', 'main', 'modelmap', mm.name || 'auto');
	uci.set('openuf', 'main', 'ufmodel', id.name || 'auto');
	const opts = [ 'inform_url', 'neighbour_scan_interval', 'rrm_request_interval', 'roam_assist_diff_db',
		'country_override', 'bootstrap_adopt_user', 'debug_dump_file', 'debug_dump_max_bytes' ];
	for (const k of opts)
		if (c[k] != null && c[k] !== '')
			uci.set('openuf', 'main', k, String(c[k]));
	const flags = [ 'use_only_unifi_wlan', 'l2_announce', 'rrm_enrichment', 'debug_dump_requests' ];
	for (const k of flags)
		if (c[k] != null)
			uci.set('openuf', 'main', k, c[k] ? '1' : '0');
	if (arr(c.keep_wlan_sections).length)
		uci.set('openuf', 'main', 'keep_wlan_section', c.keep_wlan_sections);
	if (arr(c.plugins).length)
		uci.set('openuf', 'main', 'plugin', c.plugins);
}

// The custom profile starts from what the board says about itself (the
// probe's discovery draft): its sockets, its switch geometry, its radios, a
// status LED nothing else drives. Seeded once, when no custom sections exist
// yet; from then on the sections are the user's. They are saved with the rest
// of the file whichever profile is selected, and the daemon reads them only
// while the profile is "custom".
function seedCustom(discover, presets) {
	const d = discover.draft || {};
	if (!uci.get('openuf', 'custom')) {
		uci.add('openuf', 'device', 'custom');
		const set = (k, v) => { if (v != null && v !== '') uci.set('openuf', 'custom', k, String(v)); };
		set('openwrt_board', d.openwrt_board);
		set('lan_cpueth', d.lan_cpueth);
		set('lan_name', 'lan');
		set('lan_vlanid', d.lan_vlanid);
		set('wan_cpueth', d.wan_cpueth);
		set('uplink_detect', d.uplink_detect);
		set('led', d.led);
		set('ufmodel', 'u6iw');
		if (arr(d.hwassign).length)
			uci.set('openuf', 'custom', 'hwassign', d.hwassign);
		for (const p of arr(d.ports)) {
			const sid = uci.add('openuf', 'port');
			uci.set('openuf', sid, 'idx', String(p.idx));
			if (p.ifname)
				uci.set('openuf', sid, 'ifname', p.ifname);
			if (p.swport)
				uci.set('openuf', sid, 'swport', String(p.swport));
		}
		if (d.vlan && typeof d.vlan == 'object' && !Array.isArray(d.vlan)) {
			uci.add('openuf', 'vlan', 'custom_vlan');
			if (d.vlan.device)
				uci.set('openuf', 'custom_vlan', 'device', d.vlan.device);
			if (d.vlan.cpu_lan != null)
				uci.set('openuf', 'custom_vlan', 'cpu_lan', String(d.vlan.cpu_lan));
			if (d.vlan.cpu_wan != null)
				uci.set('openuf', 'custom_vlan', 'cpu_wan', String(d.vlan.cpu_wan));
			const ports = (d.vlan.ports && !Array.isArray(d.vlan.ports)) ? d.vlan.ports : {};
			for (const label of Object.keys(ports).sort()) {
				const sid = uci.add('openuf', 'swport');
				uci.set('openuf', sid, 'label', label);
				uci.set('openuf', sid, 'num', String(ports[label]));
			}
		}
		const radio = (d.radio && !Array.isArray(d.radio)) ? d.radio : {};
		for (const band of [ 'na', 'ng' ]) {
			const r = radio[band];
			if (!r || !uci.add('openuf', 'radio', band))
				continue;
			if (r.acs_exclude_dfs != null)
				uci.set('openuf', band, 'acs_exclude_dfs', r.acs_exclude_dfs ? '1' : '0');
			if (r.htmode_floor)
				uci.set('openuf', band, 'htmode_floor', r.htmode_floor);
			if (r.htmode_max)
				uci.set('openuf', band, 'htmode_max', r.htmode_max);
		}
	}
	if (!uci.get('openuf', 'custom_identity')) {
		// Start from the identity every shipped profile uses, so a custom one
		// is a change of firmware version or model code, not a blank form.
		let u6 = null;
		for (const u of arr(presets.ufmodels))
			if (u.name == 'u6iw')
				u6 = u;
		uci.add('openuf', 'identity', 'custom_identity');
		uci.set('openuf', 'custom_identity', 'platform', (u6 && u6.platform) || 'U6IW');
		uci.set('openuf', 'custom_identity', 'model', (u6 && u6.model) || 'U6IW');
		uci.set('openuf', 'custom_identity', 'fw_pre', ((u6 && u6.model) || 'U6IW') + '.');
		if (u6 && u6.fw_ver)
			uci.set('openuf', 'custom_identity', 'fw_ver', u6.fw_ver);
		uci.set('openuf', 'custom_identity', 'required_version', '6.0.0');
	}
}

function presetMappingTable(preset) {
	if (!preset)
		return E('em', {}, _('No built-in profile is selected.'));
	const rows = [];
	for (const p of arr(preset.ports))
		rows.push(E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td' }, String(p.idx)),
			E('td', { 'class': 'td' }, p.ifname || (p.swport != null ? _('switch port %s').format(p.swport) : '-')),
			E('td', { 'class': 'td' }, p.uplink ? _('fixed uplink') : '')
		]));
	return E('div', {}, [
		E('table', { 'class': 'table' }, [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, _('Port in the controller')),
				E('th', { 'class': 'th' }, _('Port on the device')),
				E('th', { 'class': 'th' }, '')
			])
		].concat(rows)),
		E('p', {}, _('Radios: %s. Status LED: %s. Main interface: %s.').format(
			arr(preset.hwassign).join(', ') || _('all'), preset.led || _('none'), preset.lan_cpueth || '-'))
	]);
}

function downloadLink(text, filename) {
	return E('a', {
		'class': 'btn cbi-button cbi-button-action',
		'href': 'data:text/x-lua;charset=utf-8,' + encodeURIComponent(text),
		'download': filename
	}, _('Download %s').format(filename));
}

function convertBlock(state) {
	const reasons = arr(state.reasons);
	const modal = function() {
		const mode = E('select', { 'class': 'cbi-input-select' }, [
			E('option', { 'value': 'dhcp' }, _('Take an address from the network\'s DHCP server (recommended)')),
			E('option', { 'value': 'static' }, _('Use a fixed address'))
		]);
		const ip = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'placeholder': '192.168.1.20/24', 'style': 'width:100%' });
		const gw = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'placeholder': '192.168.1.1', 'style': 'width:100%' });
		const dns = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'placeholder': '192.168.1.1', 'style': 'width:100%' });
		const keep = E('input', { 'type': 'checkbox' });
		const staticBox = E('div', { 'style': 'display:none; margin:.5em 0' }, [
			E('label', {}, _('Address and prefix length')), ip,
			E('label', {}, _('Gateway')), gw,
			E('label', {}, _('DNS servers, space separated')), dns
		]);
		mode.addEventListener('change', function() { staticBox.style.display = (mode.value == 'static') ? '' : 'none'; });
		ui.showModal(_('Convert this device into an access point?'), [
			E('p', {}, _('This removes the WAN interfaces, joins the WAN port to the LAN, turns off the DHCP server, the firewall and dnsmasq, turns on every radio, and reboots. The device stops routing and reaches the network through its LAN ports. A backup of the configuration is kept, so this can be undone from the Overview page.')),
			E('p', {}, _('After the reboot the device will probably have a different address, and this page won\'t reconnect by itself. Look for it in your router\'s DHCP client list, or in the controller once it\'s adopted.')),
			E('div', { 'style': 'margin:.5em 0' }, [ E('label', {}, _('Management address')), mode ]),
			staticBox,
			E('div', { 'style': 'margin:.5em 0' }, [ E('label', {}, [ keep, ' ', _('Keep the WAN port unused (don\'t join it to the LAN)') ]) ]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(this, function() {
					const address = (mode.value == 'static') ? ip.value.trim() : 'dhcp';
					if (mode.value == 'static' && !/^\d{1,3}(\.\d{1,3}){3}\/\d{1,2}$/.test(address)) {
						ui.addNotification(null, E('p', _('Write the fixed address as address/prefix, for example 192.168.1.20/24.')), 'danger');
						return;
					}
					return callConvert(address, gw.value.trim(), dns.value.trim(), keep.checked).then(function(r) {
						if (r.code != 0) {
							ui.hideModal();
							ui.addNotification(null, E('pre', {}, _('The conversion was refused, so nothing changed:') + '\n' + (r.output || r.code)), 'danger');
							return;
						}
						ui.showModal(_('Rebooting'), [
							E('pre', {}, r.output || ''),
							E('p', { 'class': 'spinning' }, _('The device reboots now and comes back as an access point.'))
						]);
					});
				}) }, _('Convert and reboot'))
			])
		]);
	};
	return E('div', { 'class': 'cbi-section' }, [
		E('h3', {}, _('Turn this device into an access point')),
		E('p', {}, _('This device is still set up as a router: %s. An access point shouldn\'t route, serve DHCP or run a firewall, and its WAN port should work as a LAN port. openUF runs either way, but the network sees two routers until this changes.').format(reasons.join('; '))),
		E('button', { 'class': 'btn cbi-button cbi-button-negative', 'click': modal }, _('Convert to an access point and reboot'))
	]);
}

return view.extend({
	load: function() {
		return Promise.all([
			L.resolveDefault(callPresets(), {}),
			L.resolveDefault(callStatus(), {}),
			// A tarball install may have no /etc/config/openuf at all (install.sh
			// creates an empty one since 2026-09-29); a missing file must not
			// take the page down with an RPC error.
			L.resolveDefault(uci.load('openuf'), null),
			L.resolveDefault(callDiscover(), {}),
			L.resolveDefault(callConvertState(), { state: 'unknown' })
		]);
	},

	render: function(data) {
		const presets = data[0] || {}, status = data[1] || {};
		const discover = data[3] || {}, convertState = data[4] || { state: 'unknown' };
		const adopted = !!(status.state && status.state.adopted);
		const fresh = !uci.get('openuf', 'main');
		if (fresh)
			seedFromStatus(status);
		if (data[2] != null)
			seedCustom(discover, presets);
		const dsa = discover.layout == 'dsa';
		if (data[2] == null)
			ui.addNotification(null, E('p', _('This device has no /etc/config/openuf file yet, so saving here would fail. Create it with `touch /etc/config/openuf` and reload this page.')), 'warning');

		const m = new form.Map('openuf', _('openUF settings'),
			_('Which hardware this is, which UniFi access point it appears as, and how it behaves. Saving restarts openUF, which the controller sees as a pause of a few seconds.'));

		const s = m.section(form.NamedSection, 'main', 'openuf');
		s.addremove = false;
		s.tab('profile', _('Hardware and UniFi model'));
		s.tab('controller', _('Controller'));
		s.tab('features', _('WiFi behaviour'));
		s.tab('debug', _('Troubleshooting'));

		let o;
		const lock = adopted ? ' ' + _('Locked while the device is adopted: changing it would change the address the controller knows the device by, and the controller would then reject it. Use "Forget the controller" on the Overview page first, then change it and adopt again.') : '';

		// ── hardware and identity ──
		o = s.taboption('profile', form.ListValue, 'modelmap', _('Hardware profile'),
			_('Describes this board to openUF: its Ethernet ports, radios and status LED. "Automatic" uses the built-in profile for this board; if there is none, openUF won\'t start.') + lock);
		o.value('auto', presets.auto ? _('Automatic (this board: %s)').format(presets.auto) : _('Automatic (no built-in profile matches this board)'));
		// Just the product name: the board strings and the verification
		// state are for contributors, and read as noise to someone picking
		// their device.
		for (const p of arr(presets.modelmaps))
			o.value(p.name, p.title || p.name);
		o.value('custom', _('Custom profile (the device, port, vlan and radio sections of /etc/config/openuf)'));
		o.default = 'auto';
		o.rmempty = false;
		o.readonly = adopted;

		o = s.taboption('profile', form.ListValue, 'ufmodel', _('UniFi model'),
			_('The Ubiquiti access point the controller sees this device as. "Automatic" uses the profile\'s choice. Match the hardware: a WiFi 5 board should appear as a WiFi 5 model, and a single-radio board as a single-radio model.') + lock);
		o.value('auto', _('Automatic (the profile\'s choice)'));
		for (const u of arr(presets.ufmodels))
			o.value(u.name, u.title || u.name);
		o.value('custom', _('Custom model (the identity section of /etc/config/openuf)'));
		o.default = 'auto';
		o.rmempty = false;
		o.readonly = adopted;

		if (fresh)
			o.description += ' ' + _('This device is configured by its conf.lua file, and the values shown are the ones in use. Saving moves the configuration to /etc/config/openuf and changes nothing else.');

		// ── controller ──
		o = s.taboption('controller', form.Value, 'inform_url', _('Controller address'),
			_('Where the device reports to until the controller gives it another address during adoption. If the controller is on the same network, discovery finds it and this can stay as it is.'));
		o.placeholder = 'http://unifi:8080/inform';
		o.validate = function(section_id, value) {
			if (value == '' || /^https?:\/\/[^\s/]+(\/\S*)?$/.test(value))
				return true;
			return _('Must be a web address starting with http:// or https://');
		};

		o = s.taboption('controller', form.Flag, 'l2_announce', _('Announce the device on the local network'),
			_('Announces the device on UDP port 10001 so the controller lists it for adoption. Turn off only if the controller is on another network and the address above is set.'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('controller', form.Value, 'bootstrap_adopt_user', _('SSH account for adoption'),
			_('The restricted user the controller can log in as during adoption (created by `install.sh --bootstrap-adopt`). openUF locks it once the device is adopted and unlocks it after a reset. Leave empty if you adopt with the root account or by address.'));
		o.placeholder = 'ubnt';
		o.datatype = 'uciname';

		// ── WiFi behaviour ──
		o = s.taboption('features', form.Flag, 'use_only_unifi_wlan', _('Broadcast only the controller\'s WiFi networks'),
			_('Turns off WiFi networks created manually in OpenWrt, so the radios only run the controller\'s networks. Turn this off to restore them.'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('features', form.DynamicList, 'keep_wlan_section', _('Manually created WiFi networks to keep active'),
			_('OpenWrt wireless section names (for example default_radio0) that stay active even when the option above is on.'));
		o.depends('use_only_unifi_wlan', '1');
		o.datatype = 'uciname';

		o = s.taboption('features', form.DynamicList, 'plugin', _('Plugins'),
			_('Names of plugin files in /etc/openuf/plugins (without .lua), one per entry. A plugin changes the wireless settings the controller sends and runs with openUF\'s rights, so list only code you trust. Plugins enabled by an installer in /etc/openuf/plugins.enabled are loaded too and need no entry here.'));
		o.datatype = 'uciname';

		o = s.taboption('features', form.Flag, 'rrm_enrichment', _('Ask clients to report nearby networks'),
			_('Fills the controller\'s Environment view without taking the radios off their channels, by asking one client at a time to report the networks it sees (802.11k).'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('features', form.Value, 'rrm_request_interval', _('Ask a client every (seconds)'),
			_('How often a client is asked to report. Default: 600 (ten minutes).'));
		o.placeholder = '600';
		o.datatype = 'uinteger';
		o.depends('rrm_enrichment', '1');

		o = s.taboption('features', form.Value, 'neighbour_scan_interval', _('Scan for nearby networks every (seconds)'),
			_('How often the access point itself scans. 0 or empty means never. Each scan takes a radio off its channel briefly, which clients notice as a short pause.'));
		o.placeholder = '0';
		o.datatype = 'uinteger';

		o = s.taboption('features', form.Value, 'roam_assist_diff_db', _('Roaming Assistant: required signal advantage (dB)'),
			_('How much stronger another access point must hear a weak client before openUF moves the client there. The Roaming Assistant is turned on per WiFi network in the controller. Default: 8.'));
		o.placeholder = '8';
		o.datatype = 'uinteger';

		o = s.taboption('features', form.Value, 'country_override', _('Country code override'),
			_('A two-letter country code to use on the radios instead of the controller\'s. Leave empty to follow the controller.'));
		o.placeholder = _('for example SE');
		o.validate = function(section_id, value) {
			if (value == '' || /^[A-Za-z]{2}$/.test(value))
				return true;
			return _('Two letters, for example SE');
		};

		// ── troubleshooting ──
		o = s.taboption('debug', form.Value, 'debug_dump_file', _('Write the controller\'s messages to a file'),
			_('For troubleshooting only: openUF writes every message from the controller to this file. It contains WiFi passwords, so keep it on /tmp (cleared at reboot) and clear this field when done.'));
		o.placeholder = '/tmp/openuf-dump.txt';

		o = s.taboption('debug', form.Flag, 'debug_dump_requests', _('Also write what openUF sends to the controller'),
			_('Adds every outgoing report to the same file. Needs a file set above.'));
		o.rmempty = false;
		o.default = '0';

		o = s.taboption('debug', form.Value, 'debug_dump_max_bytes', _('Maximum size of that file (bytes)'),
			_('The file starts over at this size, so it can\'t fill /tmp. Default: 4194304 (4 MiB).'));
		o.placeholder = '4194304';
		o.datatype = 'uinteger';

		// ── the device's own page: openuf.web, a section of its own (a `main`
		// section means "UCI describes the daemon", see gate.uc) ──
		const sweb = m.section(form.NamedSection, 'web', 'web', _('Device page'),
			_('What a browser sees at this device\'s address. The device page shows the access point\'s state and where it\'s managed from, with openUF\'s settings behind the root password; LuCI is reached from there and has an "Exit LuCI mode" link to go back.'));
		sweb.addremove = false;
		o = sweb.option(form.Flag, 'portal', _('Open the device page instead of LuCI'),
			_('Turn off to open LuCI directly at the device\'s address, as on any OpenWrt device. Applies on the next page load.'));
		o.default = '1';
		o.rmempty = false;

		// ── custom hardware profile: what the board reported, editable ──
		const netdevs = arr(discover.netdevs).slice().sort(function(a, b) {
			return (b.bridge ? 1 : 0) - (a.bridge ? 1 : 0) || a.name.localeCompare(b.name);
		});
		const sd = m.section(form.NamedSection, 'custom', 'device', _('Custom hardware profile'),
			_('Used only when the hardware profile above is "Custom profile". Filled in from what this board reports (%s, %s), so check every line against the device: the board can\'t tell which port has which label, or which LED is free for Locate.').format(
				discover.board ? discover.board.name || discover.board.id : _('unknown board'),
				dsa ? _('one network interface per port') : (discover.layout == 'swconfig' ? _('a switch chip with a VLAN table') : _('switch layout unknown'))));
		sd.addremove = false;

		o = sd.option(form.Value, 'openwrt_board', _('OpenWrt board name'),
			_('The name OpenWrt reports for this board (vendor,model). "Automatic" matches built-in profiles by it.'));
		o.placeholder = discover.board ? discover.board.id : 'vendor,model';
		o.validate = function(section_id, value) {
			return (value == '' || /^[\w.-]+,[\w.-]+$/.test(value)) ? true : _('Written as vendor,model');
		};

		o = sd.option(form.ListValue, 'lan_cpueth', _('Main interface (its MAC address is the device\'s ID)'),
			_('The controller knows the device by this interface\'s MAC address and applies IP settings to it. On a board with one interface per port this is the LAN bridge; on a switch-chip board it\'s the LAN\'s CPU-side interface.'));
		for (const n of netdevs)
			o.value(n.name, '%s (%s%s)'.format(n.name, n.mac, n.bridge ? ', ' + _('bridge') : (n.dsa ? ', ' + _('port') : '')));
		o.rmempty = false;

		o = sd.option(form.ListValue, 'wan_cpueth', _('WAN port or interface'),
			_('The port a router uses for its uplink, listed so openUF can report it like the others; openUF doesn\'t assume the cable is in it.'));
		o.value('', _('none'));
		for (const n of netdevs)
			o.value(n.name, n.name);

		o = sd.option(form.Flag, 'uplink_detect', _('Detect the uplink port from the cable'),
			_('On a board with one interface per port, openUF finds the uplink at runtime, so the cable can be in any port. Off for switch-chip boards, which can\'t tell ports apart this way.'));
		o.enabled = 'fdb';
		o.disabled = '';
		o.default = dsa ? 'fdb' : '';

		o = sd.option(form.ListValue, 'led', _('Status LED used for Locate'),
			_('The LED that blinks for the controller\'s Locate. Pick one nothing else uses; the LEDs OpenWrt uses at boot or for WiFi activity are marked.'));
		o.value('', _('none (Locate does nothing)'));
		for (const l of arr(discover.leds)) {
			const used = arr(l.used_by);
			o.value(l.name, l.name + (used.length ? ' (' + _('used by %s').format(used.join(', ')) + ')' :
				(l.trigger != 'none' ? ' (' + _('trigger %s').format(l.trigger) + ')' : '')));
		}

		// A picker with no choices makes LuCI's dropdown throw and takes the
		// whole page down with it (seen on a board with no radio driver
		// loaded): say so instead.
		const radios = arr(discover.radios).filter(r => r.uci);
		if (radios.length) {
			o = sd.option(form.MultiValue, 'hwassign', _('Radios reported to the controller'),
				_('Select the radios openUF should manage. It ignores the rest.'));
			for (const r of radios)
				o.value(r.uci, '%s: %s, up to %s MHz%s'.format(r.uci, r.band, r.max_width || '?', r.he ? ', WiFi 6' : (r.vht ? ', WiFi 5' : ', WiFi 4')));
			o.rmempty = true;
		}
		else {
			o = sd.option(form.DummyValue, '_hwassign', _('Radios reported to the controller'));
			o.default = _('No radio found on this board. Check that its WiFi driver is loaded (`wifi status`).');
		}

		o = sd.option(form.Value, 'lan_name', _('LAN network name'), _('The OpenWrt network the main interface belongs to; "lan" on a default configuration.'));
		o.placeholder = 'lan';

		o = sd.option(form.Value, 'lan_vlanid', _('LAN VLAN id'), _('The VLAN of the LAN on the switch chip; 1 unless the board tags its CPU port.'));
		o.placeholder = '1';
		o.datatype = 'uinteger';

		// ── sockets → ports ──
		const sp = m.section(form.GridSection, 'port', _('Ethernet ports as the controller lists them'),
			_('One line per RJ45 port on the case. The controller shows the port number and ties per-port settings to it, so choose it once and don\'t renumber. The list starts in OpenWrt\'s port order, which is usually the order on the case.'));
		sp.anonymous = true;
		sp.addremove = true;
		sp.sortable = true;
		sp.nodescriptions = true;
		o = sp.option(form.Value, 'idx', _('Port number'));
		o.datatype = 'uinteger';
		o.rmempty = false;
		if (dsa) {
			o = sp.option(form.ListValue, 'ifname', _('Port on the device'));
			for (const sk of arr(discover.sockets))
				o.value(sk.netdev, '%s (%s)'.format(sk.netdev, sk.role));
		}
		else {
			o = sp.option(form.Value, 'swport', _('Switch port label'));
			o.placeholder = 'lan1';
			o = sp.option(form.Flag, 'uplink', _('Fixed uplink'));
		}

		// ── switch geometry, switch-chip boards only ──
		if (!dsa) {
			const sv = m.section(form.NamedSection, 'custom_vlan', 'vlan', _('Switch chip'),
				_('Which switch device handles the LAN, and which of its ports are CPU ports. Take this from the board\'s default configuration.'));
			sv.addremove = true;
			o = sv.option(form.Value, 'device', _('Switch device'));
			o.placeholder = 'switch0';
			o = sv.option(form.Value, 'cpu_lan', _('CPU port of the LAN'));
			o.datatype = 'uinteger';
			o = sv.option(form.Value, 'cpu_wan', _('CPU port of the WAN'));
			o.datatype = 'uinteger';
			const sw = m.section(form.GridSection, 'swport', _('Switch port labels'),
				_('Which switch port connects to which port on the case.'));
			sw.anonymous = true;
			sw.addremove = true;
			sw.nodescriptions = true;
			o = sw.option(form.Value, 'label', _('Label'));
			o.placeholder = 'lan1';
			o.rmempty = false;
			o = sw.option(form.Value, 'num', _('Physical port'));
			o.datatype = 'uinteger';
			o.rmempty = false;
		}

		// ── per-band radio policy ──
		const radioByBand = {};
		for (const r of arr(discover.radios))
			radioByBand[r.openuf_band] = r;
		for (const band of [ 'na', 'ng' ]) {
			const rd = radioByBand[band] || {};
			const sr = m.section(form.NamedSection, band, 'radio',
				band == 'na' ? _('5 GHz radio: what "Auto" means on this board') : _('2.4 GHz radio: what "Auto" means on this board'),
				_('Overrides the controller where the board needs it: widths the driver advertises but can\'t run, and DFS channels to avoid. Leave empty to follow the controller.'));
			sr.addremove = true;
			if (band == 'na') {
				o = sr.option(form.Flag, 'acs_exclude_dfs', _('Keep automatic channel selection off DFS channels'),
					_('DFS (radar) channels need a minute of silence before use and may have to be left at any time.'));
				o.rmempty = true;
			}
			o = sr.option(form.ListValue, 'htmode_floor', _('Narrowest channel width to use'));
			o.value('', _('no floor'));
			for (const md of arr(rd.modes))
				if (md != 'NOHT')
					o.value(md, md);
			o = sr.option(form.ListValue, 'htmode_max', _('Widest channel width to use'));
			o.value('', _('no cap'));
			for (const md of arr(rd.modes))
				if (md != 'NOHT')
					o.value(md, md);
			o = sr.option(form.DynamicList, 'channel', _('Channels allowed for automatic selection'));
			o.datatype = 'uinteger';
		}

		// ── custom UniFi identity ──
		const si = m.section(form.NamedSection, 'custom_identity', 'identity', _('Custom UniFi model'),
			_('Used only when "UniFi model" above is "Custom model". Take the model code and firmware version from Ubiquiti\'s firmware catalogue. The controller compares the version exactly, so a prefix or a "+" shows a permanent "Update available".'));
		si.addremove = false;
		o = si.option(form.Value, 'platform', _('Platform code'), _('For example U6IW or UHDIW.'));
		o.rmempty = false;
		o = si.option(form.Value, 'model', _('Model code'), _('Usually the same as the platform code.'));
		o.rmempty = false;
		o = si.option(form.Value, 'fw_ver', _('Firmware version'), _('Numbers only, like 6.8.2.15592.'));
		o.rmempty = false;
		o.validate = function(section_id, value) {
			return /^\d+\.\d+\.\d+\.\d+$/.test(value) ? true : _('Four numbers separated by dots, for example 6.8.2.15592');
		};
		o = si.option(form.Value, 'fw_pre', _('Firmware name prefix'), _('For example U6IW. (with the dot). Empty means the model code plus a dot.'));
		o = si.option(form.Value, 'fw_buildtime', _('Firmware build time'), _('Cosmetic: only the discovery broadcast uses it. Written as YYMMDD.HHMM.'));
		o = si.option(form.Value, 'fw_factoryver', _('Factory firmware version'), _('Cosmetic, as above.'));
		o = si.option(form.Value, 'required_version', _('Minimum controller version'), _('6.0.0 when empty.'));
		o.placeholder = '6.0.0';
		o = si.option(form.Value, 'bootver', _('Boot loader version'), _('Usually left empty.'));

		// ── which sections show, from the two dropdowns ──
		const presetByName = {};
		for (const p of arr(presets.modelmaps))
			presetByName[p.name] = p;
		return m.render().then(function(node) {
			// lookupOption walks the rendered DOM, so only now.
			const mmOpt = m.lookupOption('modelmap', 'main')[0];
			const ufOpt = m.lookupOption('ufmodel', 'main')[0];
			const presetMapping = E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Ports, radios and LED of the selected built-in profile')),
				E('p', { 'class': 'cbi-section-descr' }, _('A custom model keeps the built-in profile\'s mapping. To change the mapping, choose "Custom profile" above, which starts from what this board reports.')),
				E('div', { 'id': 'openuf-preset-mapping' })
			]);
			const exportBlock = E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Share this profile')),
				E('p', { 'class': 'cbi-section-descr' }, _('Once saved, you can export the custom profile as a profile file for the openUF project, so other owners of this board can use it. The export notes that the maintainers haven\'t verified it.')),
				E('button', { 'class': 'btn cbi-button', 'click': ui.createHandlerFn(this, function() {
					return callExport().then(function(r) {
						if (!r || r.error) {
							ui.addNotification(null, E('p', _('Nothing to export: %s').format(r ? r.error : '')), 'warning');
							return;
						}
						ui.showModal(_('Profile file %s').format(r.filename), [
							E('textarea', { 'style': 'width:100%; height:50vh; font-family:monospace; font-size:12px', 'readonly': 'readonly' }, [ r.text ]),
							E('div', { 'class': 'right' }, [
								E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Close')), ' ',
								downloadLink(r.text, r.filename)
							])
						]);
					});
				}) }, _('Export the saved custom profile as a file'))
			]);
			const extras = E('div', {}, [ presetMapping, exportBlock ]);
			if (!fresh && convertState.state == 'router')
				extras.appendChild(convertBlock(convertState));

			// A named section carries the id on its field container, a grid
			// section on the section itself; hide the whole section either way.
			function show(id, on) {
				const el = node.querySelector('#cbi-openuf-' + id);
				const sec = el ? (el.closest('.cbi-section') || el) : null;
				if (sec)
					sec.style.display = on ? '' : 'none';
			}
			function refresh() {
				const mm = mmOpt.formvalue('main'), uf = ufOpt.formvalue('main');
				const customDev = (mm == 'custom'), customId = (uf == 'custom');
				for (const id of [ 'custom', 'port', 'custom_vlan', 'swport', 'na', 'ng' ])
					show(id, customDev);
				show('custom_identity', customId);
				presetMapping.style.display = (!customDev && customId) ? '' : 'none';
				exportBlock.style.display = customDev ? '' : 'none';
				const presetName = (mm == 'auto') ? presets.auto : mm;
				dom.content(presetMapping.querySelector('#openuf-preset-mapping'), presetMappingTable(presetByName[presetName]));
			}
			mmOpt.onchange = refresh;
			ufOpt.onchange = refresh;
			refresh();
			return E('div', {}, [ node, extras ]);
		});
	}
});
