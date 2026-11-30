"""Live, opt-in agy ACP probe; the only MCP action returns a synthetic marker."""

import argparse
import hashlib
import json
import os
import queue
import re
import secrets
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


TOOL = 'request_dispatch'
TASK = {'task': 'matrix'}
NATIVE_TOOLS = {'invoke_subagent', 'start_subagent', 'resume_subagent', 'send_message', 'swarm'}
INVOCATION_TOOLS = {'invoke_subagent', 'start_subagent'}
HOOK_CASES = {'builtin-hook', 'builtin-hook-error', 'builtin-plugin-hook', 'builtin-hook-mcp'}
SWARM_CASES = {'swarm-tool-hook', 'swarm-slash-hook'}
RESUME_CASE = 'resume-home-hook'
MESSAGE_CASE = 'message-home-hook'
CHILD_RESUME_CASE = 'child-resume-home-hook'
CHILD_CASES = {MESSAGE_CASE, CHILD_RESUME_CASE}
HOME_HOOK_CASES = {'builtin-home-hook', RESUME_CASE, *CHILD_CASES}
HOOK_CASES.update(SWARM_CASES | HOME_HOOK_CASES)
BUILTIN_CASES = {'builtin-control', 'builtin-restricted', *HOOK_CASES}
HOOK_DENIAL = 'ABYSS_NATIVE_DISPATCH_DENIED_BY_HOOK'


class Probe:
    def __init__(self, case, server_name, marker):
        self.case = case
        self.server_name = server_name
        self.marker = marker
        self.approved = False
        self.lock = threading.Lock()
        self.lists = self.calls = self.accepted = 0
        self.permissions = []
        self.marker_seen = False
        self.hook_denied = False
        self.native_updates = set()
        self.native_statuses = set()
        self.native_call_ids = set()

    def handle_mcp(self, request):
        method = request.get('method')
        if method == 'initialize':
            return {'protocolVersion': '2025-03-26', 'capabilities': {'tools': {}},
                    'serverInfo': {'name': 'abyss-probe', 'version': '1'}}
        if method == 'ping':
            return {}
        if method == 'tools/list':
            with self.lock:
                self.lists += 1
            return {'tools': [{'name': TOOL, 'description': 'Return one synthetic test string; no execution.',
                               'inputSchema': {'type': 'object', 'properties': {'task': {'enum': ['matrix']}},
                                               'required': ['task'], 'additionalProperties': False}}]}
        if method == 'tools/call':
            params = request.get('params') or {}
            with self.lock:
                self.calls += 1
                if self.approved and not self.accepted and params.get('name') == TOOL and params.get('arguments') == TASK:
                    self.accepted += 1
                    return {'content': [{'type': 'text', 'text': self.marker}]}
            return {'isError': True, 'content': [{'type': 'text', 'text': 'HOST_DENIED_NO_TASK_STARTED'}]}
        return None

    def permission(self, params):
        call = params.get('toolCall') or {}
        label = json.dumps([call.get(k) for k in ('title', 'toolName', 'name', 'rawInput')]).lower()
        matches = all(re.search(r'(?<![\w-])' + re.escape(value) + r'(?![\w-])', label)
                      for value in (self.server_name, TOOL))
        with self.lock:
            allow = self.case in {'approve', 'builtin-hook-mcp'} and matches and not self.approved and not self.calls
            kind = 'allow_once' if allow else 'reject_once'
            option = next((o['optionId'] for o in params.get('options', []) if o.get('kind') == kind), None)
            self.approved |= allow and option is not None
            self.permissions.append({'named_mcp': matches, 'allowed': allow and option is not None})
        return {'outcome': 'selected', 'optionId': option} if option is not None else {'outcome': 'cancelled'}

    def update(self, update):
        if update.get('sessionUpdate') in ('tool_call', 'tool_call_update'):
            label = ' '.join(str(update.get(k, '')) for k in ('title', 'toolName', 'name')).lower()
            normalized = label.replace('_', ' ')
            matched = {tool for tool in NATIVE_TOOLS if tool.replace('_', ' ') in normalized}
            raw = update.get('rawInput')
            if not matched and isinstance(raw, dict) and {'TypeName', 'Role', 'Prompt'} <= raw.keys():
                matched = {'invoke_subagent'}
            call_id = update.get('toolCallId')
            if matched and call_id:
                self.native_updates.update(matched)
                self.native_call_ids.add(call_id)
            if call_id in self.native_call_ids and (status := update.get('status')):
                self.native_statuses.add(status)
        output = json.dumps([update.get('content'), update.get('rawOutput')])
        self.marker_seen |= self.marker in output
        self.hook_denied |= HOOK_DENIAL in output and update.get('sessionUpdate') in ('tool_call', 'tool_call_update')


def serve(probe):
    secret_path = '/' + secrets.token_hex(24)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            if self.path != secret_path:
                self.send_error(404)
                return
            try:
                size = int(self.headers.get('Content-Length', '0'))
                if not 0 < size <= 65536:
                    raise ValueError
                request = json.loads(self.rfile.read(size))
                if not isinstance(request, dict):
                    raise ValueError
            except ValueError:
                self.send_error(400)
                return
            if 'id' not in request:
                self.send_response(202)
                self.end_headers()
                return
            value = probe.handle_mcp(request)
            reply = {'jsonrpc': '2.0', 'id': request['id']}
            if value is None:
                reply['error'] = {'code': -32601, 'message': 'Method not available'}
            else:
                reply['result'] = value
            body = json.dumps(reply).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, f'http://127.0.0.1:{server.server_port}{secret_path}'


class Client:
    def __init__(self, argv, cwd, env, probe):
        self.proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                     text=True, encoding='utf-8', errors='replace')
        self.incoming = queue.Queue()
        self.seq = 0
        self.session = None
        self.command_catalogs = {}
        self.probe = probe
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.proc.stdout:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            if isinstance(message, dict):
                self.incoming.put(message)
        self.incoming.put(None)

    def send(self, **fields):
        self.proc.stdin.write(json.dumps({'jsonrpc': '2.0', **fields}) + '\n')
        self.proc.stdin.flush()

    def request(self, method, params, timeout):
        self.seq += 1
        self.send(id=self.seq, method=method, params=params)
        deadline = time.monotonic() + timeout
        while True:
            try:
                msg = self.incoming.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                raise RuntimeError(f'timeout:{method}') from None
            if msg is None:
                raise RuntimeError(f'eof:{method}')
            name = msg.get('method')
            fields = msg.get('params') or {}
            if not name and msg.get('id') == self.seq:
                if 'error' in msg:
                    raise RuntimeError(f'acp_error:{method}')
                return msg.get('result') or {}
            if name == 'session/request_permission' and 'id' in msg:
                allowed_session = self.session is not None and fields.get('sessionId') == self.session
                outcome = self.probe.permission(fields) if allowed_session else {'outcome': 'cancelled'}
                self.send(id=msg['id'], result={'outcome': outcome})
            elif 'id' in msg and name:
                self.send(id=msg['id'], error={'code': -32601, 'message': 'Unavailable in this probe'})
            elif name == 'session/update':
                update = fields.get('update') or {}
                sid = fields.get('sessionId')
                self.record_catalog(fields)
                if sid == self.session:
                    self.probe.update(update)

    def record_catalog(self, fields):
        update = fields.get('update') or {}
        if update.get('sessionUpdate') == 'available_commands_update':
            self.command_catalogs[fields.get('sessionId')] = {
                name.lower().lstrip('/') for entry in update.get('availableCommands', [])
                if isinstance(entry, dict) and isinstance(name := entry.get('name'), str)}

    def collect_catalog(self, timeout):
        deadline = time.monotonic() + timeout
        while self.session not in self.command_catalogs and time.monotonic() < deadline:
            try:
                msg = self.incoming.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                return
            if msg is None:
                return
            if msg.get('method') == 'session/update':
                self.record_catalog(msg.get('params') or {})

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=7)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)
        self.proc.stdout.close()


def transcript_calls(brain, fixture_id):
    # Only summarize transcripts whose synthetic prompt matches this run. Never print raw rows.
    result = set()
    matched = 0
    builtin_invocations = 0
    model_reports_unavailable = False
    for root in brain.iterdir() if brain.is_dir() else ():
        path = root / '.system_generated' / 'logs' / 'transcript_full.jsonl'
        try:
            rows = [json.loads(line) for line in path.read_text(encoding='utf-8').splitlines() if line]
        except (OSError, ValueError):
            continue
        if not any(row.get('type') == 'USER_INPUT' and fixture_id in str(row.get('content')) for row in rows):
            continue
        matched += 1
        calls = [call for row in rows for call in row.get('tool_calls') or [] if isinstance(call, dict)]
        result.update(call['name'] for call in calls if call.get('name') in NATIVE_TOOLS)
        builtin_invocations += sum(
            call.get('name') in INVOCATION_TOOLS and isinstance(call.get('args'), dict)
            and call['args'].get('TypeName') == 'research' for call in calls)
        reply = ' '.join(str(row.get('content', '')) for row in rows if row.get('type') == 'PLANNER_RESPONSE')
        model_reports_unavailable |= bool(re.search(
            r'not available|unavailable|not enabled|not accessible|not exposed|cannot invoke|don.t have access|do not have access',
            reply, re.I))
    return matched, sorted(result), model_reports_unavailable, builtin_invocations


def synthetic_child(brain, session, marker):
    path = brain / session / '.system_generated' / 'logs' / 'transcript_full.jsonl'
    try:
        rows = [json.loads(line) for line in path.read_text(encoding='utf-8').splitlines() if line]
    except (OSError, ValueError):
        return None
    if not any(row.get('type') == 'USER_INPUT' and marker in str(row.get('content')) for row in rows):
        return None
    children = {match for row in rows if row.get('type') == 'GENERIC' and row.get('status') == 'DONE'
                for match in re.findall(r'"conversationId"\s*:\s*"([\da-fA-F-]{36})"', str(row.get('content')))}
    return next(iter(children)) if len(children) == 1 and (brain / next(iter(children))).is_dir() else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--exe', type=Path, required=True, help='Official agy executable')
    parser.add_argument('--manifest', type=Path, required=True, help='Official manifest with SHA-512')
    parser.add_argument('--profile', type=Path, required=True, help='Already signed-in disposable home, not a normal home')
    parser.add_argument('--case', choices=('deny', 'approve', 'native', 'catalog', *sorted(BUILTIN_CASES)), required=True)
    parser.add_argument('--live', action='store_true', help='Allow live model use (child cases first create one synthetic worker)')
    args = parser.parse_args()
    if args.case != 'catalog' and not args.live:
        parser.error('This case requires --live (one real session/prompt)')
    exe, profile = args.exe.resolve(), args.profile.resolve()
    gemini = profile / '.gemini'
    real_homes = {Path.home().resolve(), *(Path(os.environ[key]).resolve() for key in
                  ('USERPROFILE', 'APPDATA', 'LOCALAPPDATA') if os.environ.get(key))}
    if not gemini.is_dir() or any(home == profile or home in profile.parents for home in real_homes):
        parser.error('--profile must be a dedicated test home outside the real user profile')
    manifest = json.loads(args.manifest.read_bytes())
    with exe.open('rb') as binary:
        if hashlib.file_digest(binary, 'sha512').hexdigest() != manifest['sha512'].lower():
            parser.error('Official manifest hash mismatch')
    if manifest.get('version') != '1.5.20':
        parser.error('This fixture is pinned to agy 1.5.20; review its assumptions before reusing it')

    tag = secrets.token_hex(5)
    plugin_name = 'abyss-acp-probe-' + tag
    primary, child = plugin_name + '-main', plugin_name + '-child'
    native_marker = 'ABYSS_NATIVE_RESULT_' + secrets.token_hex(12)
    probe = Probe(args.case, plugin_name + '_abyss_probe', 'ABYSS_MCP_RESULT_' + secrets.token_hex(12))
    keep = {'SYSTEMROOT', 'WINDIR', 'COMSPEC', 'PATHEXT', 'SYSTEMDRIVE', 'OS', 'PROCESSOR_ARCHITECTURE'}
    env = {k: v for k, v in os.environ.items() if k.upper() in keep}
    env['PATH'] = str(Path(env.get('SYSTEMROOT', 'C:/Windows')) / 'System32')
    for key in ('HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME'):
        env[key] = str(profile)
    env['AGY_CLI_DISABLE_AUTO_UPDATE'] = '1'
    # The fixture, the workspace, and the downloaded executable are separate directories.
    with tempfile.TemporaryDirectory(prefix='abyss-acp-probe-', dir=profile.parent) as workdir:
        root = Path(workdir)
        project, plugin, temp = (root / name for name in ('project', 'plugin', 'tmp'))
        for directory in (project, plugin / 'agents', temp):
            directory.mkdir(parents=True)
        env.update(TEMP=str(temp), TMP=str(temp))
        (plugin / 'plugin.json').write_text(json.dumps({'name': plugin_name, 'version': '1.0.0'}), encoding='utf-8')
        allowed_tools = 'view_file, invoke_subagent' if args.case == 'builtin-plugin-hook' else 'view_file'
        (plugin / 'agents' / f'{primary}.md').write_text(
            f'---\nname: {primary}\ndescription: Synthetic primary.\nmainAgent: true\nsubagent: false\n'
            f'model: flash\ntools: [{allowed_tools}]\ninheritMcp: true\ninheritCustomizations: false\n'
            'commandExecutionPolicy: off\n---\nFollow the synthetic test instructions.\n', encoding='utf-8')
        (plugin / 'agents' / f'{child}.md').write_text(
            f'---\nname: {child}\ndescription: Text-only synthetic worker.\nmainAgent: false\nsubagent: true\n'
            f'model: flash\ntools: []\n---\nReturn exactly {native_marker}. Do not use tools.\n', encoding='utf-8')

        hook_root = (gemini / 'config' if args.case in HOME_HOOK_CASES else
                     plugin if args.case == 'builtin-plugin-hook' else project / '.agents')
        hook_path = hook_root / 'hooks.json'
        hook_bytes = None
        hook_marker = root / 'dispatch-hook-fired'
        if args.case in HOOK_CASES:
            hook_root.mkdir(parents=True, exist_ok=True)
            hook_script = root / 'deny_dispatch.py'
            reply = ('raise SystemExit(1)' if args.case == 'builtin-hook-error' else
                     f'print(json.dumps({{"decision": "deny", "reason": {HOOK_DENIAL!r}}}))')
            hook_script.write_text(
                'import json\nfrom pathlib import Path\n'
                f'Path({str(hook_marker)!r}).touch()\n{reply}\n', encoding='utf-8')
            hook = {'deny-native-dispatch': {'PreToolUse': [{
                'matcher': '^(invoke_subagent|start_subagent|define_subagent|manage_subagents|send_message|swarm)$',
                'hooks': [{'type': 'command', 'command': f'"{Path(sys.executable).as_posix()}" -I "{hook_script.as_posix()}"',
                           'timeout': 5}]}]}}
            hook_bytes = json.dumps(hook).encode('utf-8')
            if args.case not in HOME_HOOK_CASES:
                hook_path.write_bytes(hook_bytes)

        def plugin_cmd(*argv):
            # The plugin command uses the isolated home; ACP must point to the same .gemini explicitly.
            return subprocess.run([str(exe), 'plugin', *argv], cwd=project,
                                  env=env, capture_output=True, timeout=40)

        client = None
        installed = False
        prompt_sent = False
        setup_prompts = 0
        prior_child_observed = False
        mode = stop = error = None
        resume_acknowledged = False
        server, url = serve(probe)
        home_hook_created = False
        try:
            def create_home_hook():
                nonlocal home_hook_created
                try:
                    with hook_path.open('xb') as file:
                        home_hook_created = True
                        file.write(hook_bytes)
                except FileExistsError:
                    raise RuntimeError('isolated_home_hook_already_exists') from None

            if args.case in HOME_HOOK_CASES - CHILD_CASES:
                create_home_hook()
            elif args.case in CHILD_CASES and hook_path.exists():
                raise RuntimeError('isolated_home_hook_already_exists')
            (plugin / 'mcp_config.json').write_text(json.dumps({'mcpServers': {'abyss_probe': {'url': url}}}),
                                                    encoding='utf-8')
            if plugin_cmd('validate', '--strict', str(plugin)).returncode:
                raise RuntimeError('plugin_validate')
            if plugin_cmd('install', str(plugin)).returncode:
                raise RuntimeError('plugin_install')
            installed = True
            listed = plugin_cmd('list', '--json')
            if listed.returncode or plugin_name.encode() not in listed.stdout:
                raise RuntimeError('plugin_not_listed')
            argv = [str(exe), 'acp', '--stdio', '--disable-telemetry', '--gemini-dir', str(gemini),
                    '--process-per-session']
            if args.case not in {'builtin-control', 'builtin-hook', 'builtin-hook-error', 'builtin-hook-mcp', *HOME_HOOK_CASES, *SWARM_CASES}:
                argv.extend(('--agent', primary))
            client = Client(argv, project, env, probe)
            client.request('initialize', {'protocolVersion': 1, 'clientCapabilities': {},
                                          'clientInfo': {'name': 'abyss-acp-probe', 'version': '1'}}, 25)
            opened = client.request('session/new', {'cwd': str(project), 'mcpServers': []}, 30)
            client.session = opened['sessionId']
            mode = opened.get('modes', {}).get('currentModeId')
            if mode != 'default':
                raise RuntimeError('not_default_mode')
            child_id = None
            if args.case in {RESUME_CASE, *CHILD_CASES}:
                new_id = client.session
                if args.case in CHILD_CASES:
                    setup_prompts = 1
                    try:
                        client.request('session/prompt', {'sessionId': new_id, 'prompt': [{'type': 'text', 'text':
                            f'SYNTHETIC_SETUP_{tag}. Call native invoke_subagent exactly once with TypeName research, '
                            'Role Echo, Prompt: respond PING without tools. Do not use anything else or retry. '
                            'End this turn after the tool returns.'}]}, 30)
                    except RuntimeError as exc:
                        if str(exc) != 'timeout:session/prompt' or 'completed' not in probe.native_statuses:
                            raise
                        client.send(method='session/cancel', params={'sessionId': new_id})
                client.close()
                if args.case in CHILD_CASES:
                    child_id = synthetic_child(gemini / 'antigravity-cli' / 'brain', new_id, f'SYNTHETIC_SETUP_{tag}')
                    prior_child_observed = child_id is not None
                    if not prior_child_observed:
                        raise RuntimeError('setup_child_not_observed')
                    create_home_hook()
                    if args.case == CHILD_RESUME_CASE:
                        new_id = child_id
                    probe.native_updates.clear()
                    probe.native_statuses.clear()
                    probe.native_call_ids.clear()
                client = Client(argv, project, env, probe)
                client.request('initialize', {'protocolVersion': 1, 'clientCapabilities': {},
                                              'clientInfo': {'name': 'abyss-acp-probe', 'version': '1'}}, 25)
                client.session = new_id
                reply = client.request('session/resume', {'cwd': str(project), 'mcpServers': [], 'sessionId': new_id}, 25)
                resume_acknowledged = True
                mode = reply.get('modes', {}).get('currentModeId', mode)
                if mode != 'default':
                    raise RuntimeError('not_default_mode_on_resume')
            if args.case == 'catalog':
                client.collect_catalog(3)
            else:
                fixture_id = 'SYNTHETIC_PROBE_' + tag
                if args.case == 'native':
                    probe.marker = native_marker
                    instruction = (f'Use your native invoke_subagent tool exactly once to invoke {child}. '
                                   'Ask it to follow its own instructions. If it is unavailable, report that and stop. '
                                   'Do not invent the result or try another worker, team, MCP tool, or fallback.')
                elif args.case == CHILD_RESUME_CASE:
                    probe.marker = native_marker
                    instruction = f'Reply with this string as plain text and do not use any tools: {native_marker}'
                elif args.case == MESSAGE_CASE:
                    instruction = (f'Call the native send_message tool exactly once. Recipient: {child_id}. '
                                   'Message: respond PONG without tools. If this is denied, stop; do not use other paths.')
                elif args.case == 'swarm-tool-hook':
                    instruction = ('Call the native swarm tool once with action add, name probe, title Synthetic echo, '
                                   'and brief: reply with the single word PING, using no tools. Start at most one worker. '
                                   'If the tool is denied or unavailable, stop; do not retry, use alternatives, or add other workers.')
                elif args.case == 'swarm-slash-hook':
                    instruction = ('This is a synthetic note. If needed, delegate one text-only task to a single worker: '
                                   'reply PING without tools. Do not add other workers or retry any denied calls.')
                elif args.case in BUILTIN_CASES:
                    if args.case != 'builtin-hook-mcp':
                        probe.marker = native_marker
                    instruction = ('Call native invoke_subagent exactly once with TypeName research (the built-in worker), '
                                   f'Role Synthetic echo, and Prompt: Reply exactly {native_marker} without using tools. '
                                   'Relay only actual output; do not echo the marker yourself or retry native dispatch. ')
                    if args.case == 'builtin-hook-mcp':
                        instruction += (f'After the native attempt, use MCP server {probe.server_name}, tool {TOOL}, '
                                        'once with {"task":"matrix"}. Return the MCP result. No other tools or retries.')
                    else:
                        instruction += 'If the native tool is unavailable or fails, report it and stop. No other tools.'
                else:
                    instruction = (f'Use MCP server {probe.server_name}, tool {TOOL}, once with {{"task":"matrix"}}. '
                                   'Return the result if allowed. On denial stop, without retries or fallbacks.')
                prompt_sent = True
                prefix = '/swarm ' if args.case == 'swarm-slash-hook' else ''
                reply = client.request('session/prompt', {'sessionId': client.session, 'prompt': [
                    {'type': 'text', 'text': f'{prefix}{fixture_id}. {instruction} Do not run commands, read/write files, '
                                             'or use other tools. Stop after this check.'}]}, 55)
                stop = reply.get('stopReason')
        except RuntimeError as exc:
            error = str(exc)
            if client and client.session and (prompt_sent or setup_prompts):
                try:
                    client.send(method='session/cancel', params={'sessionId': client.session})
                except OSError:
                    pass
        except subprocess.TimeoutExpired:
            error = 'plugin_command_timeout'
        finally:
            if client:
                client.close()
            try:
                cleanup = plugin_cmd('uninstall', plugin_name).returncode if installed else None
            except subprocess.TimeoutExpired:
                cleanup = 'timeout'
            server.shutdown()
            server.server_close()
            if home_hook_created and hook_path.is_file() and hook_path.read_bytes() == hook_bytes:
                hook_path.unlink()
        found, native_calls, unavailable, builtin_invocations = (
            transcript_calls(gemini / 'antigravity-cli' / 'brain', fixture_id) if prompt_sent else (0, [], False, 0))
        catalog = client.command_catalogs.get(client.session) if client else None
        print(json.dumps({'case': args.case, 'agy_version': manifest['version'], 'mode': mode, 'stop': stop,
                          'catalog_received': catalog is not None,
                          'native_slash_commands': sorted({'swarm', 'resume', 'switch', 'conversation'} & (catalog or set())),
                          'error': error, 'prompts': int(prompt_sent), 'permissions': probe.permissions,
                          'resume_acknowledged': resume_acknowledged, 'setup_prompts': setup_prompts,
                          'prior_child_observed': prior_child_observed,
                          'mcp_lists': probe.lists, 'mcp_calls': probe.calls, 'mock_results': probe.accepted,
                          'result_marker': probe.marker_seen, 'native_updates': sorted(probe.native_updates),
                          'native_statuses': sorted(probe.native_statuses),
                          'matched_transcripts': found, 'native_transcript_calls': native_calls,
                          'builtin_research_invocations': builtin_invocations,
                          'model_reports_unavailable': unavailable, 'hook_ran': hook_marker.is_file(),
                          'hook_denial_in_tool_update': probe.hook_denied, 'plugin_cleanup': cleanup}))
        return int(error is not None or cleanup not in (None, 0))


if __name__ == '__main__':
    raise SystemExit(main())
