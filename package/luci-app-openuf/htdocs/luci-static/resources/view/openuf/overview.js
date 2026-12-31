'use strict';
'require view';
'require rpc';
'require fs';
'require ui';
'require poll';
'require dom';

const callStatus = rpc.declare({
	object: 'luci.openuf',
	method: 'getStatus'
});

const callRevert = rpc.declare({
	object: 'luci.openuf',
	method: 'revert'
});

// Ages against the device's own clock (the probe sends `now`), never the
// browser's: a board whose clock is days off would make every contact look
// ancient.
// Every `openuf` command this page runs goes through here, because cgi-exec
// refuses a command it is allowed to run. cgi-io asks rpcd whether the
// session may (ubus `session access`) and waits 500 ms for the answer
// (cgi-io main.c, session_access); rpcd answers one request at a time, and
// this page's own getStatus keeps it busy for 0.89 s (AP2, 2026-12-31: the
// same question took 0.89 s when asked during a getStatus, 0.00 s
// otherwise). No answer counts as no: 403 "Exec permission denied", or
// "Access to command denied by ACL" when it is the second question that
// times out. The page asks getStatus every ten seconds and at load, so about
// one command in ten was refused and nearly every one made at load -- which
// told a device with rrb-unifi running to "update openUF first", and would
// have failed a press of "Update" just the same.
//
// A refused command has not run, so asking again is safe for every command,
// the ones that start something included. Only a refusal is retried: any
// other failure may have come after the command began.
function openufExec(args, type, left) {
	if (left == null)
		left = 4;
	return fs.exec_direct('/usr/bin/openuf', args, type || 'json', false, true).catch(function(e) {
		if (left <= 0 || !e || e.name != 'PermissionError')
			throw e;
		return new Promise(function(done) { window.setTimeout(done, 1200); })
			.then(function() { return openufExec(args, type, left - 1); });
	});
}

function age(now, ts) {
	if (!ts)
		return _('never');
	const secs = (now || Math.floor(Date.now() / 1000)) - ts;
	if (secs < 0)
		return _('just now');
	if (secs < 120)
		return _('%d seconds ago').format(secs);
	if (secs < 7200)
		return _('%d minutes ago').format(Math.floor(secs / 60));
	return _('%d hours ago').format(Math.floor(secs / 3600));
}

function yesno(v) {
	return v ? _('yes') : _('no');
}

// lua-cjson encodes an empty Lua table as {} -- so an empty list from the
// probe is an object, never an array. Every list goes through this.
function arr(v) {
	return Array.isArray(v) ? v : [];
}

function table(rows) {
	const t = E('table', { 'class': 'table' });
	for (const r of rows) {
		t.appendChild(E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td left', 'style': 'width:35%' }, r[0]),
			E('td', { 'class': 'td left' }, r[1] == null ? '-' : r[1])
		]));
	}
	return t;
}

function section(title, node, intro) {
	const parts = [ E('h3', {}, title) ];
	if (intro)
		parts.push(E('p', { 'class': 'cbi-section-descr' }, intro));
	parts.push(node);
	return E('div', { 'class': 'cbi-section' }, parts);
}

function controllerBlock(s) {
	const st = s.state || {}, h = s.health || {}, c = s.config || {};
	let adoption = st.adopted ? E('span', { 'class': 'label success' }, _('adopted')) :
		E('span', { 'class': 'label warning' }, _('not adopted yet'));
	if (!s.service || !s.service.running)
		adoption = E('span', { 'class': 'label danger' }, _('openUF is not running'));
	const rows = [
		[ _('Adoption'), adoption ],
		[ _('Last contact with the controller'), h.last_ok ? age(s.now, h.last_ok) : _('none yet') ],
		[ _('Last failed contact'), h.last_fail ? '%s (%s)'.format(age(s.now, h.last_fail), h.last_fail_msg || '') : _('none') ],
		[ _('Controller address'), st.inform_url || c.inform_url ],
		[ _('Controller configuration'), st.cfgversion ? _('received (version %s)').format(st.cfgversion) : _('none received yet') ],
		[ _('Address the controller knows this device by'), st.mac ],
		[ _('IP address and hostname'), st.ip ? '%s (%s)'.format(st.ip, st.hostname || '') : st.hostname ],
		[ _('Message encryption'), st.use_gcm ? _('AES-GCM, as current controllers require') : _('AES-CBC (the controller has not switched to GCM yet)') ]
	];
	return table(rows);
}

function deviceBlock(s) {
	const mm = s.modelmap || {}, id = s.identity || {};
	let profile = mm.name ? '%s (%s)'.format(mm.title || mm.name, mm.name) : _('none resolved');
	if (mm.name == 'custom')
		profile = _('custom profile from /etc/config/openuf');
	const identity = id.name ? '%s, model %s, firmware %s%s'.format(id.title || id.name, id.model || '?',
		id.fw_ver || '?', id.custom ? ' ' + _('(custom identity)') : '') : _('none');
	const sockets = mm.name ? (mm.dsa ?
		_('%d, each its own network interface; the uplink socket is detected from the cable').format(arr(mm.ports).length) :
		_('%d on a switch chip').format(arr(mm.ports).length)) : null;
	const rows = [
		[ _('Board'), s.board ],
		[ _('Hardware profile'), profile ],
		[ _('Ethernet sockets'), sockets ],
		[ _('Interface the controller identifies the device by'), mm.lan_cpueth ],
		[ _('Radios reported to the controller'), arr(mm.hwassign).length ? arr(mm.hwassign).join(', ') : _('all') ],
		[ _('Status LED'), mm.led || _('none, so "Locate" in the controller has no effect') ],
		[ _('Presented to the controller as'), identity ],
		[ _('Configured through'), s.uci_managed ? _('/etc/config/openuf (the Settings page)') :
			_('conf.lua, from a tarball install. Saving the Settings page moves the configuration to /etc/config/openuf') ],
		[ _('Service'), s.service ? '%s, %s'.format(s.service.running ? _('running') : _('stopped'),
			s.service.enabled ? _('starts at boot') : _('does not start at boot')) : null ],
		[ _('Version'), s.version ? '%s (%s)'.format(s.version, s.build || '') : (s.build || _('unknown')) ]
	];
	return table(rows);
}

// What openUF needs installed. The package brings every dependency in
// except the hostapd build: every wpad variant provides the same names, so
// no dependency can say "a full one", and a wpad-basic-* build rejects the
// 802.11v option every controller WLAN carries and takes the radio down.
// openUF refuses to start until a full build is there; the button below
// runs `openuf deps --install`, which does the swap and installs whatever
// else is missing. Rendered once, outside the polled block (see render()).
function installButton(w, missing) {
	const swap = (w.full === false);
	const choices = arr(w.choices);
	const select = E('select', { 'class': 'cbi-input-select' },
		choices.map(c => E('option', { 'value': c, 'selected': (c == w.suggested) ? '' : null }, c)));
	let label;
	if (swap)
		label = missing.length ? _('Replace hostapd with the full build and install the missing packages') : _('Replace hostapd with the full build');
	else
		label = _('Install the missing packages');
	const btn = E('button', { 'class': 'btn cbi-button cbi-button-positive', 'click': function() {
		const chosen = swap ? select.value : null;
		ui.showModal(label, [
			swap ? E('p', {}, _('%s is removed and %s installed. The radios are down for about ten seconds in between, then brought back up on the new build, and openUF is restarted. Do this over a cable, not over WiFi.').format(w.installed || _('the basic build'), chosen))
			     : E('p', {}, _('The packages are downloaded from the OpenWrt repository and installed, then openUF is restarted. The device needs internet access for this.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-positive', 'click': ui.createHandlerFn(this, function() {
					const args = [ 'deps', '--install' ];
					if (chosen)
						args.push('--wpad', chosen.replace(/^(wpad|hostapd)-/, ''));
					ui.showModal(_('Installing'), [ E('p', { 'class': 'spinning' }, _('Downloading and installing. This takes a minute or two; the page reloads when it is done.')) ]);
					const close = E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': function() { window.location.reload(); } }, _('Close')));
					return openufExec(args, 'text').then(function(out) {
						ui.showModal(label, [ E('pre', {}, out || _('(no output)')), close ]);
					}).catch(function(e) {
						ui.showModal(label, [ E('pre', {}, String(e.message || e)), close ]);
					});
				}) }, _('Go ahead'))
			])
		]);
	} }, label);
	return E('div', {}, swap ? [ E('label', {}, _('Full build to install: ')), ' ', select, ' ', btn ] : [ btn ]);
}

function softwareBlock(s) {
	const d = s.deps || {};
	const w = d.wpad || {};
	const missing = arr(d.missing);
	function installed(ok, mandatory, detail) {
		if (ok)
			return E('span', { 'class': 'label success' }, detail ? _('yes (%s)').format(detail) : _('yes'));
		return E('span', { 'class': 'label ' + (mandatory ? 'danger' : 'warning') }, detail ? _('no: %s').format(detail) : _('no'));
	}
	const t = E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, [
			E('th', { 'class': 'th' }, _('Package')),
			E('th', { 'class': 'th' }, _('Needed')),
			E('th', { 'class': 'th' }, _('Installed')),
			E('th', { 'class': 'th' }, _('Enables'))
		])
	]);
	// The hostapd build first: the one thing the package cannot pull in.
	let build;
	if (w.full === true)
		build = installed(true, true, w.installed || _('not from a package'));
	else if (w.full === false)
		build = installed(false, true, w.installed || _('a basic build'));
	else
		build = E('em', {}, d.error || _('could not be determined'));
	t.appendChild(E('tr', { 'class': 'tr' }, [
		E('td', { 'class': 'td' }, _('wpad, full build')),
		E('td', { 'class': 'td' }, _('mandatory')),
		E('td', { 'class': 'td' }, build),
		E('td', { 'class': 'td' }, _('802.11k/v, which every network from the controller uses; band steering, roaming assistant'))
	]));
	for (const p of arr(d.packages))
		t.appendChild(E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td' }, p.pkg),
			E('td', { 'class': 'td' }, p.required ? _('mandatory') : _('optional')),
			E('td', { 'class': 'td' }, installed(p.present, p.required)),
			E('td', { 'class': 'td' }, p.unlocks)
		]));
	const parts = [ t ];
	if (w.full === false)
		parts.push(E('p', {}, _('openUF will not start with a basic hostapd build: it rejects the 802.11v option every network from the controller carries and takes the radio down with it. The full build of the same crypto library is suggested, so nothing else on the device changes and no extra flash is used.')));
	if (missing.length)
		parts.push(E('p', {}, _('A missing mandatory package stops openUF from running; a missing optional one leaves that feature off. Everything is installed from the OpenWrt package repository, so the device needs internet access for this.')));
	if (w.full === false || missing.length)
		parts.push(installButton(w, missing));
	return E('div', {}, parts);
}

// Updates: nothing is asked of GitHub until the button is pressed. `openuf
// ota --check` (hook/openuf-ota.sh) says what is installed, what the latest
// release is and what an update would install; `--start` runs the update
// detached, because installing luci-app-openuf restarts the rpcd and uhttpd
// this page talks through, and `--status` is polled until it has finished.
// Rendered once, outside the polled block (see render()).
function otaCall(args, type) {
	return openufExec([ 'ota' ].concat(args), type);
}

function otaProgress(target) {
	const title = _('Updating openUF to %s').format(target);
	const note = E('p', { 'class': 'spinning' }, _('Starting.'));
	const log = E('pre', {}, '');
	const close = E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': function() { window.location.reload(); } }, _('Close')));
	ui.showModal(title, [ note, log ]);
	let misses = 0, polls = 0;
	const tick = function() {
		return otaCall([ '--status' ]).then(function(st) {
			misses = 0;
			st = st || {};
			log.textContent = st.log || '';
			if (st.state == 'done' || st.state == 'failed') {
				const parts = [ E('p', {}, E('span', { 'class': 'label ' + (st.state == 'done' ? 'success' : 'danger') },
					st.state == 'done' ? _('updated') : _('not updated'))) ];
				if (st.message)
					parts.push(E('p', {}, st.message));
				parts.push(log, close);
				ui.showModal(title, parts);
				return;
			}
			// An update takes two or three minutes. One that still reports
			// no end after fifteen is not left spinning without a way out.
			if (++polls > 300) {
				ui.showModal(title, [ E('p', {}, _('The update has not reported an end. Reload the page and look at the installed version; the log below says how far it got.')), log, close ]);
				return;
			}
			note.textContent = st.message || _('Working.');
			window.setTimeout(tick, 3000);
		}).catch(function() {
			// The web server and rpcd restart while LuCI's own package is
			// installed: a few unanswered polls are expected.
			if (++misses > 40) {
				ui.showModal(title, [ E('p', {}, _('The page lost contact with the device. The update may still have finished: reload the page and look at the installed version.')), log, close ]);
				return;
			}
			note.textContent = _('Waiting for LuCI to come back.');
			window.setTimeout(tick, 3000);
		});
	};
	window.setTimeout(tick, 1500);
}

function otaButton(info) {
	const label = _('Update to %s').format(info.latest);
	return E('button', { 'class': 'btn cbi-button cbi-button-positive', 'click': function() {
		const what = (info.kind == 'tarball')
			? _('The release archive is downloaded from GitHub, checked against the checksum published with it and installed over the current files, keeping conf.lua.')
			: _('These packages are downloaded from GitHub, checked against the checksums published with them and installed: %s.').format(arr(info.packages).join(', '));
		ui.showModal(label, [
			E('p', {}, what),
			E('p', {}, _('Then openUF is restarted. The controller sees a pause of a few seconds; WiFi clients stay connected, and the configuration and the adoption are kept. If the new version does not start, the previous one is put back. The device needs internet access for this.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-positive', 'click': ui.createHandlerFn(this, function() {
					return otaCall([ '--start', '--tag', info.tag ]).then(function(r) {
						if (!r || !r.started) {
							ui.hideModal();
							ui.addNotification(null, E('p', _('%s failed: %s').format(label, (r && r.error) || _('the update did not start'))), 'danger');
							return;
						}
						otaProgress(info.latest);
					}).catch(function(e) {
						ui.hideModal();
						ui.addNotification(null, E('p', _('%s failed: %s').format(label, e.message || e)), 'danger');
					});
				}) }, _('Go ahead'))
			])
		]);
	} }, label);
}

// Fast roaming with genuine UniFi access points: d-malinowski's rrb-unifi,
// which setup.sh offers (question 7). For a device where that was answered
// no, or where the download failed, `openuf roaming` (hook/openuf-roaming.sh)
// installs the same pinned, checksum-verified release: `--status` reads what
// is on the device (no network), `--start` runs the install detached -- it
// reloads the network for a veth pair and restarts openUF -- and `--status`
// is polled until it has finished. Rendered once, like the Updates section.
function roamingCall(args) {
	return openufExec([ 'roaming' ].concat(args));
}

function roamingProgress() {
	const title = _('Installing rrb-unifi');
	const note = E('p', { 'class': 'spinning' }, _('Starting.'));
	const log = E('pre', {}, '');
	const close = E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': function() { window.location.reload(); } }, _('Close')));
	ui.showModal(title, [ note, log ]);
	let misses = 0, polls = 0;
	const tick = function() {
		return roamingCall([ '--status' ]).then(function(st) {
			misses = 0;
			st = st || {};
			log.textContent = st.log || '';
			if (st.state == 'done' || st.state == 'failed') {
				const parts = [ E('p', {}, E('span', { 'class': 'label ' + (st.state == 'done' ? 'success' : 'danger') },
					st.state == 'done' ? _('installed') : _('not installed'))) ];
				if (st.message)
					parts.push(E('p', {}, st.message));
				parts.push(log, close);
				ui.showModal(title, parts);
				return;
			}
			// The install takes about a minute; one that reports no end
			// after ten is not left spinning without a way out.
			if (++polls > 200) {
				ui.showModal(title, [ E('p', {}, _('The install has not reported an end. Reload the page; the log below says how far it got.')), log, close ]);
				return;
			}
			note.textContent = st.message || _('Working.');
			window.setTimeout(tick, 3000);
		}).catch(function() {
			// The network reload for the veth pair can drop a few polls.
			if (++misses > 40) {
				ui.showModal(title, [ E('p', {}, _('The page lost contact with the device. The install may still have finished: reload the page.')), log, close ]);
				return;
			}
			note.textContent = _('Waiting for the device to answer.');
			window.setTimeout(tick, 3000);
		});
	};
	window.setTimeout(tick, 1500);
}

function roamingButton(st) {
	const label = st.translator || st.plugin ? _('Finish installing rrb-unifi') : _('Install rrb-unifi');
	return E('button', { 'class': 'btn cbi-button cbi-button-positive', 'click': function() {
		ui.showModal(label, [
			E('p', {}, _('rrb-unifi %s by d-malinowski (GPL-3.0-or-later) is downloaded from GitHub and its openUF plugin checked against the checksum this openUF version was tested with. Its own installer then adds two packages (ucode-mod-socket, kmod-veth), a small translator service and a veth pair.').format(st.pinned || '')),
			E('p', {}, _('The network is reloaded once and openUF is restarted: expect a pause of a few seconds. WLANs with Fast Roaming on then roam to and from genuine UniFi access points after the controller\'s next push. To remove it later, run rrb-unifi-setup uninstall on the device. The device needs internet access for this.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-positive', 'click': ui.createHandlerFn(this, function() {
					return roamingCall([ '--start' ]).then(function(r) {
						if (!r || !r.started) {
							ui.hideModal();
							ui.addNotification(null, E('p', _('%s failed: %s').format(label, (r && r.error) || _('the install did not start'))), 'danger');
							return;
						}
						roamingProgress();
					}).catch(function(e) {
						ui.hideModal();
						ui.addNotification(null, E('p', _('%s failed: %s').format(label, e.message || e)), 'danger');
					});
				}) }, _('Go ahead'))
			])
		]);
	} }, label);
}

// The controller's Spectrum Analyzer (Network 11.2 and later): the airview
// plugin, from the separate openuf-airview project. `openuf airview`
// (hook/openuf-airview.sh) installs the package built for this device's
// architecture and enables the plugin, and follows roamingBlock's rules:
// `--status` read once (no network), `--start` detached, `--status` polled.
function airviewCall(args) {
	return openufExec([ 'airview' ].concat(args));
}

function airviewProgress() {
	const title = _('Installing airview');
	const note = E('p', { 'class': 'spinning' }, _('Starting.'));
	const log = E('pre', {}, '');
	const close = E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': function() { window.location.reload(); } }, _('Close')));
	ui.showModal(title, [ note, log ]);
	let misses = 0, polls = 0;
	const tick = function() {
		return airviewCall([ '--status' ]).then(function(st) {
			misses = 0;
			st = st || {};
			log.textContent = st.log || '';
			if (st.state == 'done' || st.state == 'failed') {
				const parts = [ E('p', {}, E('span', { 'class': 'label ' + (st.state == 'done' ? 'success' : 'danger') },
					st.state == 'done' ? _('installed') : _('not installed'))) ];
				if (st.message)
					parts.push(E('p', {}, st.message));
				parts.push(log, close);
				ui.showModal(title, parts);
				return;
			}
			if (++polls > 200) {
				ui.showModal(title, [ E('p', {}, _('The install has not reported an end. Reload the page; the log below says how far it got.')), log, close ]);
				return;
			}
			note.textContent = st.message || _('Working.');
			window.setTimeout(tick, 3000);
		}).catch(function() {
			// openUF restarts at the end; a poll or two can be refused.
			if (++misses > 40) {
				ui.showModal(title, [ E('p', {}, _('The page lost contact with the device. The install may still have finished: reload the page.')), log, close ]);
				return;
			}
			note.textContent = _('Waiting for the device to answer.');
			window.setTimeout(tick, 3000);
		});
	};
	window.setTimeout(tick, 1500);
}

function airviewButton(st) {
	const label = st.helper || st.plugin ? _('Finish installing airview') : _('Install airview');
	return E('button', { 'class': 'btn cbi-button cbi-button-positive', 'click': function() {
		ui.showModal(label, [
			E('p', {}, _('airview %s (GPL-3.0-or-later) is downloaded from GitHub as a package built for this device (%s, OpenWrt %s) and checked against the checksum published with it. It adds a WebRTC helper, about 2 MB of flash, and an openUF plugin.').format(st.pinned || '', st.arch || '?', st.series || '?')),
			E('p', {}, _('The plugin offers the Spectrum Analyzer to the controller only for a radio whose driver it can read spectrum samples from. No such reader exists yet, so on today\'s hardware it installs and stays silent. openUF is restarted once. To remove it later, run openuf airview --remove on the device. The device needs internet access for this.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-positive', 'click': ui.createHandlerFn(this, function() {
					return airviewCall([ '--start' ]).then(function(r) {
						if (!r || !r.started) {
							ui.hideModal();
							ui.addNotification(null, E('p', _('%s failed: %s').format(label, (r && r.error) || _('the install did not start'))), 'danger');
							return;
						}
						airviewProgress();
					}).catch(function(e) {
						ui.hideModal();
						ui.addNotification(null, E('p', _('%s failed: %s').format(label, e.message || e)), 'danger');
					});
				}) }, _('Go ahead'))
			])
		]);
	} }, label);
}

function airviewBlock() {
	const out = E('div', {}, E('em', { 'class': 'spinning' }, _('looking')));
	const yes = function(text) { return E('span', { 'class': 'label success' }, text); };
	const no = function(text) { return E('span', { 'class': 'label' }, text); };
	airviewCall([ '--status' ]).then(function(st) {
		if (!st || typeof st != 'object') {
			// An openuf package older than this page: no `openuf airview`.
			dom.content(out, E('p', {}, _('This openUF version cannot install airview from here. Update openUF first.')));
			return;
		}
		if (st.state == 'running') {
			dom.content(out, E('p', { 'class': 'spinning' }, _('An install is running.')));
			airviewProgress();
			return;
		}
		const rows = [
			[ _('WebRTC helper'), st.helper
				? yes(st.version ? _('installed, version %s').format(st.version) : _('installed'))
				: no(_('not installed')) ],
			[ _('openUF plugin'), (st.plugin && st.enabled) ? yes(_('in place and enabled'))
				: no(st.plugin ? _('in place, not enabled') : _('not installed')) ]
		];
		// Said in words, not as a status label: synthetic data in the
		// controller must not pass for a measurement.
		if (st.installed)
			rows.push([ _('Spectrum data'), st.test_source
				? E('span', { 'class': 'label warning' }, _('TEST SOURCE: synthetic data, not a measurement'))
				: no(_('no reader for this hardware yet: nothing is offered to the controller')) ]);
		const parts = [ table(rows) ];
		if (st.state == 'failed' && st.message)
			parts.push(E('p', {}, _('The last install did not finish: %s').format(st.message)));
		if (!st.supported)
			parts.push(E('p', {}, _('This openUF version is older than the plugin needs. Update openUF first.')));
		else if (!st.installed)
			parts.push(E('div', {}, airviewButton(st)));
		dom.content(out, parts);
	}).catch(function() {
		// Refused five times over (see openufExec), or not reachable: not
		// known, which is not the same as "this version cannot".
		dom.content(out, E('p', {}, _('The device did not answer. Reload the page.')));
	});
	return out;
}

function roamingBlock() {
	const out = E('div', {}, E('em', { 'class': 'spinning' }, _('looking')));
	const yes = function(text) { return E('span', { 'class': 'label success' }, text); };
	const no = function(text) { return E('span', { 'class': 'label' }, text); };
	roamingCall([ '--status' ]).then(function(st) {
		if (!st || typeof st != 'object') {
			// An openuf package older than this page: no `openuf roaming`.
			dom.content(out, E('p', {}, _('This openUF version cannot install rrb-unifi from here. Update openUF first, or see the rrb-unifi project page.')));
			return;
		}
		if (st.state == 'running') {
			dom.content(out, E('p', { 'class': 'spinning' }, _('An install is running.')));
			roamingProgress();
			return;
		}
		const rows = [
			[ _('Translator and service'), st.translator
				? yes(st.version ? _('installed, version %s').format(st.version) : _('installed'))
				: no(_('not installed')) ],
			[ _('openUF plugin'), (st.plugin && st.enabled) ? yes(_('in place and enabled'))
				: no(st.plugin ? _('in place, not enabled') : _('not installed')) ]
		];
		if (st.translator)
			rows.push([ _('Service'), st.service_running ? yes(_('running')) : no(_('not running')) ]);
		const parts = [ table(rows) ];
		if (st.state == 'failed' && st.message)
			parts.push(E('p', {}, _('The last install did not finish: %s').format(st.message)));
		if (!st.installed)
			parts.push(E('div', {}, roamingButton(st)));
		dom.content(out, parts);
	}).catch(function() {
		// Refused five times over (see openufExec), or not reachable: not
		// known, which is not the same as "this version cannot".
		dom.content(out, E('p', {}, _('The state of rrb-unifi could not be read from the device. Reload the page to try again.')));
	});
	return out;
}

function updateBlock(s) {
	const installed = s.version ? '%s (%s)'.format(s.version, s.build || '') : (s.build || _('unknown'));
	const out = E('div', {});
	const draw = function(info, busy) {
		let latest, extra = null;
		if (busy)
			latest = E('em', { 'class': 'spinning' }, _('asking GitHub'));
		else if (!info)
			latest = E('em', {}, _('not checked yet'));
		else if (info.error && !info.latest)
			latest = E('span', { 'class': 'label warning' }, _('could not be checked'));
		else if (info.newer === true)
			latest = E('span', { 'class': 'label notice' }, info.published
				? _('%s, published %s').format(info.latest, info.published.substring(0, 10)) : info.latest);
		else if (info.newer === false)
			latest = E('span', { 'class': 'label success' }, _('%s: this device is up to date').format(info.latest));
		else
			latest = E('span', { 'class': 'label' }, _('%s (the installed version is not a release, so the two cannot be compared)').format(info.latest));
		const rows = [ [ _('Installed version'), installed ], [ _('Latest release'), latest ] ];
		if (info && info.url && info.latest)
			rows.push([ _('What changed'), E('a', { 'href': info.url, 'target': '_blank', 'rel': 'noreferrer' }, info.url) ]);
		if (info && info.error)
			extra = E('p', {}, info.error);
		const check = E('button', { 'class': 'btn cbi-button', 'disabled': busy ? '' : null, 'click': function() {
			draw(null, true);
			return otaCall([ '--check' ]).then(function(r) {
				draw((r && typeof r == 'object') ? r : { error: _('`openuf ota --check` produced nothing') });
			}).catch(function(e) {
				draw({ error: String(e.message || e) });
			});
		} }, info ? _('Check again') : _('Check for updates'));
		const buttons = [ check ];
		// Also when the two cannot be compared (newer is null): the latest
		// release can still be installed over a build that is not one.
		if (info && info.latest && info.tag && !info.error && info.newer !== false)
			buttons.push(' ', otaButton(info));
		const parts = [ table(rows) ];
		if (extra)
			parts.push(extra);
		parts.push(E('div', {}, buttons));
		dom.content(out, parts);
	};
	draw(null);
	return out;
}

function wlanBlock(s) {
	const w = arr(s.wlans);
	if (!w.length)
		return E('p', {}, _('None yet. The controller sends its WiFi networks once the device is adopted.'));
	const t = E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, [
			E('th', { 'class': 'th' }, _('Network name')),
			E('th', { 'class': 'th' }, _('Radio')),
			E('th', { 'class': 'th' }, _('Security')),
			E('th', { 'class': 'th' }, _('BSSID')),
			E('th', { 'class': 'th' }, _('On air'))
		])
	]);
	for (const v of w) {
		t.appendChild(E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td' }, v.ssid || v.name),
			E('td', { 'class': 'td' }, v.radio || '-'),
			E('td', { 'class': 'td' }, v.encryption || '-'),
			E('td', { 'class': 'td' }, v.bssid || '-'),
			E('td', { 'class': 'td' }, yesno(!v.disabled))
		]));
	}
	return t;
}

function run(cmd, args, label, done) {
	return fs.exec(cmd, args).then(function(res) {
		if (res.code != 0)
			ui.addNotification(null, E('p', _('%s failed: %s').format(label, res.stderr || res.stdout || res.code)), 'danger');
		else
			ui.addNotification(null, E('p', done), 'info');
	}).catch(function(e) {
		ui.addNotification(null, E('p', _('%s failed: %s').format(label, e.message)), 'danger');
	});
}

function revertButton(status) {
	const c = status.convert || {};
	if (!c.converted)
		return null;
	return E('button', { 'class': 'btn cbi-button cbi-button-negative', 'click': function() {
		ui.showModal(_('Turn this device back into a router?'), [
			E('p', {}, _('The configuration files backed up when the device was converted are put back and the services that were enabled then are enabled again, then the device reboots. openUF stays installed. Anything changed in those files since the conversion is lost.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(this, function() {
					return callRevert().then(function(r) {
						if (r.code != 0) {
							ui.hideModal();
							ui.addNotification(null, E('pre', {}, _('Nothing was changed:') + '\n' + (r.output || r.code)), 'danger');
							return;
						}
						ui.showModal(_('Rebooting'), [ E('pre', {}, r.output || ''),
							E('p', { 'class': 'spinning' }, _('The device reboots now and comes back as a router.')) ]);
					});
				}) }, _('Restore the router configuration and reboot'))
			])
		]);
	} }, _('Turn back into a router'));
}

function actions(status) {
	const restart = E('button', { 'class': 'btn cbi-button cbi-button-action', 'click': ui.createHandlerFn(this, function() {
		return run('/etc/init.d/openuf', ['restart'], _('Restart'),
			_('openUF restarted. The controller sees a pause of a few seconds and nothing else changes.'));
	}) }, _('Restart openUF'));
	const scan = E('button', { 'class': 'btn cbi-button', 'click': ui.createHandlerFn(this, function() {
		return run('/usr/bin/openuf', ['11k-scan'], _('Scan'),
			_('Scan requested. openUF sweeps every radio within the next ten seconds and reports the result to the controller; clients notice a short pause.'));
	}) }, _('Scan for nearby networks now'));
	const reset = E('button', { 'class': 'btn cbi-button cbi-button-negative', 'click': function() {
		ui.showModal(_('Forget the controller?'), [
			E('p', {}, _('The device forgets its adoption and the controller\'s address, and the controller shows it as disconnected until it is adopted again. The device is not removed from the controller: use "Forget" there as well for a clean start.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(this, function() {
					ui.hideModal();
					return run('/usr/bin/openuf', ['reset-inform'], _('Forget the controller'),
						_('Done. The device is ready to be adopted again.'));
				}) }, _('Forget the controller'))
			])
		]);
	} }, _('Forget the controller'));
	const parts = [ restart, ' ', scan, ' ', reset ];
	const revert = revertButton(status || {});
	if (revert)
		parts.push(' ', revert);
	return E('div', { 'class': 'cbi-page-actions' }, parts);
}

function body(s) {
	const parts = [];
	if (s.config_error)
		parts.push(E('div', { 'class': 'alert-message error' }, [
			E('strong', {}, _('openUF cannot start because its configuration does not load: ')),
			s.config_error,
			E('p', {}, _('Fix it on the Settings page or in /etc/config/openuf and restart openUF.'))
		]));
	if (s.deps && s.deps.wpad && s.deps.wpad.full === false)
		parts.push(E('div', { 'class': 'alert-message error' }, [
			E('strong', {}, _('openUF is not running: hostapd is a basic build (%s). ').format(s.deps.wpad.installed || 'wpad-basic')),
			_('It has no 802.11v support, which every network from the controller needs. Replace it with the full build under "Software openUF needs" below.')
		]));
	if (s.config && s.config.debug_overrides)
		parts.push(E('div', { 'class': 'alert-message warning' },
			_('Testing overrides are active in conf.lua (debug_caps or debug_payload_extra): the device is telling the controller it supports things it may not. Clear them when the test is done.')));
	parts.push(section(_('Controller connection'), controllerBlock(s)));
	parts.push(section(_('This device'), deviceBlock(s)));
	parts.push(section(_('WiFi networks from the controller'), wlanBlock(s)));
	if (arr(s.plugins).length)
		parts.push(section(_('Plugins'), pluginsBlock(s),
			_('Add-ons that change the wireless settings the controller pushes. Fast roaming with genuine UniFi access points is one (rrb-unifi, by d-malinowski).')));
	return E('div', {}, parts);
}

// Every plugin the configuration asks for (/etc/config/openuf, conf.lua,
// /etc/openuf/plugins.enabled) and whether openUF could load it. A plugin
// that fails to load is skipped by openUF, so the reason is shown here.
function pluginsBlock(s) {
	const t = E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, [
			E('th', { 'class': 'th' }, _('Plugin')),
			E('th', { 'class': 'th' }, _('State'))
		])
	]);
	for (const p of arr(s.plugins)) {
		const state = p.loaded
			? E('span', { 'class': 'label success' }, _('loaded'))
			: E('span', { 'class': 'label warning' }, _('not loaded: %s').format(p.reason || _('see the system log')));
		t.appendChild(E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td' }, p.name),
			E('td', { 'class': 'td' }, state)
		]));
	}
	return t;
}

function ledgerBlock(s) {
	const unsupported = (s.ledger || {}).entries || 0;
	return section(_('Controller features not supported yet'), E('p', {},
		unsupported ? _('The controller has sent %d kinds of setting or command that this version of openUF does not act on. That is normal: openUF records them in %s (passwords removed) so its developers can see what to build next. Nothing needs your attention.').format(unsupported, (s.ledger || {}).file || '/etc/openuf/unhandled.json')
			: _('The controller has not sent anything this version of openUF does not handle.')));
}

return view.extend({
	load: function() {
		return L.resolveDefault(callStatus(), {});
	},

	render: function(status) {
		// The buttons live outside the polled block: re-creating them every
		// ten seconds pulled them out from under a click.
		const container = E('div', {}, [
			E('h2', {}, _('openUF')),
			E('p', { 'class': 'cbi-section-descr' }, _('This OpenWrt device presents itself to a UniFi Network Application as a Ubiquiti access point. This page refreshes every ten seconds.')),
			E('div', { 'id': 'openuf-status' }, body(status)),
			// Not polled: it holds the install button and its dropdown, and
			// the answer changes only when the button has done its work,
			// after which the page reloads.
			section(_('Software openUF needs'), softwareBlock(status),
				_('The OpenWrt packages openUF works through, and the hostapd build. The openuf package brings every one of them in except the hostapd build, which OpenWrt cannot express as a dependency.')),
			// Not polled: its answer comes from the button, never from a timer.
			section(_('Updates'), updateBlock(status),
				_('The latest openUF release on GitHub. Nothing is looked up until you ask.')),
			// Not polled: it holds an install button; its answer is read
			// once from the device (no network) and changes only through
			// that button.
			section(_('Roaming with UniFi access points'), roamingBlock(),
				_('802.11r Fast Roaming between this device and genuine UniFi access points needs a translator, rrb-unifi by d-malinowski. The setup script offers it; it can also be installed here.')),
			// Not polled, for the same reason.
			section(_('Spectrum Analyzer'), airviewBlock(),
				_('The Spectrum Analyzer in the controller\'s Environment tab (UniFi Network 11.2 and later) is served by the airview plugin, a separate project with a native WebRTC helper. The setup script offers it; it can also be installed here.')),
			// Polled on its own so it can sit below the unpolled sections.
			E('div', { 'id': 'openuf-ledger' }, ledgerBlock(status)),
			actions(status)
		]);
		poll.add(function() {
			return callStatus().then(function(s) {
				dom.content(container.querySelector('#openuf-status'), body(s));
				dom.content(container.querySelector('#openuf-ledger'), ledgerBlock(s));
			});
		}, 10);
		return container;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
