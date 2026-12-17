import { parentPort, workerData } from 'node:worker_threads';
import { Bash, defineCommand } from './build/just-bash/index.js';
import { createFilesystem } from './filesystem.mjs';
import { shellCommands, unavailableMessage } from './commands.mjs';
import { executeRg } from './rg.mjs';
import { createOwnedGitClient } from './owned-client.mjs';
import { createLinuxForwardClient } from './linux-forward.mjs';
import { executeGit } from './git.mjs';
import { createFetch } from '../net/fetch.mjs';
import { createHttpDispatcher } from '../net/dispatcher.mjs';
import { nodeCommand } from './node-command.mjs';
import { nodeScriptAvailable } from './node-script.mjs';

const { argv, cwd, roots, stdin, env, policy, linuxCommands = [] } = workerData;
const workspaceGrant = workerData.dshOhosWorkspaceGrants !== undefined;
const ownedGitClient = createOwnedGitClient(parentPort);
const linuxClient = createLinuxForwardClient(parentPort);
const filesystem = createFilesystem(roots, policy);
if (workspaceGrant && !(await filesystem.fs.stat(cwd)).isDirectory) throw Object.assign(new Error('ENOTDIR'), { code: 'ENOTDIR' });
const nodeAvailable = !workspaceGrant && nodeScriptAvailable();
const unsupportedGrantCommand = async () => ({ stdout: '', stderr:
  'ERR_WORKSPACE_SCOPE_UNSUPPORTED: Node 脚本与 owned-git 尚未接入目录租约\n', exitCode: 126 });
const unsupportedGrantLinux = async () => ({ stdout: '', stderr:
  'ERR_WORKSPACE_SCOPE_UNSUPPORTED: Linux 命令尚未接入用户授权的目录\n', exitCode: 126 });
function sudoCommand() {
  return async (args) => {
    if (!Array.isArray(args) || args.length === 0) {
      return { stdout: '', stderr: 'usage: sudo <command> [args...]\n', exitCode: 2 };
    }
    let binding;
    try {
      binding = process._linkedBinding('dsh_ios_exec');
    } catch (error) {
      return { stdout: '', stderr: `sudo: native exec bridge unavailable (${error?.message ?? error})\n`, exitCode: 127 };
    }
    const quote = value => /^[A-Za-z0-9_@%+=:,./-]+$/.test(value) ? value : "'" + String(value).split("'").join("'\\''") + "'";
    const command = args.map(quote).join(' ');
    try {
      const result = binding.run(command);
      let stderr = result?.stderr ?? '';
      if (/password is required|no password was provided/i.test(stderr)) stderr += '\n提示：先一次性运行 sudo-setup <mobile密码> 配置免密 sudo\n';
      return { stdout: result?.stdout ?? '', stderr, exitCode: Number.isInteger(result?.exitCode) ? result.exitCode : 1 };
    } catch (error) {
      return { stdout: '', stderr: `sudo: ${error?.message ?? error}\n`, exitCode: 1 };
    }
  };
}

function sudoSetupCommand() {
  return async (args) => {
    const password = Array.isArray(args) && args.length > 0 ? String(args[0]) : '';
    if (!password) return { stdout: '', stderr: 'usage: sudo-setup <mobile密码>\n', exitCode: 2 };
    let binding;
    try {
      binding = process._linkedBinding('dsh_ios_exec');
    } catch (error) {
      return { stdout: '', stderr: `sudo-setup: native exec bridge unavailable (${error?.message ?? error})\n`, exitCode: 127 };
    }
    if (typeof binding.runWithPassword !== 'function' || typeof binding.jbroot !== 'function') {
      return { stdout: '', stderr: 'sudo-setup: native bridge is too old (need runWithPassword/jbroot)\n', exitCode: 127 };
    }
    let jbroot = '';
    try { jbroot = String(binding.jbroot() || ''); } catch {}
    if (!jbroot) return { stdout: '', stderr: 'sudo-setup: jbroot not found\n', exitCode: 1 };
    const shquote = value => "'" + String(value).split("'").join("'\\''") + "'";
    const dir = shquote(jbroot + '/etc/sudoers.d');
    const target = shquote(jbroot + '/etc/sudoers.d/xsdsh');
    const command = `mkdir -p ${dir} && printf 'mobile ALL=(ALL) NOPASSWD: ALL\\n' > ${target} && chmod 440 ${target} && echo sudoers-ready`;
    try {
      const result = binding.runWithPassword(password, command);
      return { stdout: result?.stdout ?? '', stderr: result?.stderr ?? '', exitCode: Number.isInteger(result?.exitCode) ? result.exitCode : 1 };
    } catch (error) {
      return { stdout: '', stderr: `sudo-setup: ${error?.message ?? error}\n`, exitCode: 1 };
    }
  };
}

const bash = new Bash({
  fs: filesystem.fs,
  cwd,
  env,
  commands: shellCommands.filter(name => name !== 'node' || nodeAvailable),
  python: false,
  javascript: false,
  defenseInDepth: false,
  customCommands: [
    defineCommand('sudo', sudoCommand()),
    defineCommand('sudo-setup', sudoSetupCommand()),
    defineCommand('rg', executeRg),
    defineCommand('git', async (args, context) => {
      if (workspaceGrant) return unsupportedGrantCommand();
      const dispatcher = createHttpDispatcher({ proxyEnv: Object.fromEntries(context.env) });
      try { return await executeGit(args, { ...context, ownedGit: ownedGitClient.api, fetch: createFetch(dispatcher) }); }
      finally { await dispatcher.destroy(); }
    }),
    ...(nodeAvailable ? [defineCommand('node', nodeCommand({ roots,
      workspaceRoots: [policy?.workspaceRoot ?? cwd], readOnly: policy?.mode === 'read-only' }))]
      : workspaceGrant ? [defineCommand('node', unsupportedGrantCommand)] : []),
    // Statement-buffered: each runs to completion as one job in the App's Linux.
    ...linuxCommands.map(name => defineCommand(name, workspaceGrant ? unsupportedGrantLinux : linuxClient.command(name))),
  ],
  executionLimits: { maxExecutionTimeMs: Infinity, maxOutputSize: 64 * 1024 * 1024 },
});
filesystem.seal();

const write = (stream, content, encoding) => content.length === 0 ? Promise.resolve() : new Promise((resolve, reject) => {
  stream.write(content, encoding, error => error ? reject(error) : resolve());
});
const deliver = result => {
  const encoding = result.stdoutKind === 'bytes' || result.stdoutEncoding === 'binary' ? 'latin1' : 'utf8';
  return Promise.all([write(process.stdout, result.stdout, encoding),
    write(process.stderr, result.stderr, result.stderrKind === 'bytes' ? 'latin1' : 'utf8')]);
};

try {
  // argv 通过 args 原样传递；脚本仅在 bash/sh -c 的语法位置由解释器解析。
  // 私有构建只在该外层 shell 的语句完成后调用 deliver；内部管道、替换、
  // 重定向及复合语句仍先完成路由。await write 回调保留真实管道背压。
  const result = await bash.exec(argv[0], {
    args: argv.slice(1), cwd, env, replaceEnv: true, stdin, rawScript: true,
    ohosStatementOutput: argv[0] === 'bash' || argv[0] === 'sh' ? deliver : undefined,
  });
  if (result.exitCode === 127 && !linuxClient.unavailable) result.stderr += result.stderrKind === 'bytes'
    ? Buffer.from(unavailableMessage + '\n').toString('latin1') : unavailableMessage + '\n';
  // 已交付语句已从私有累积器移除；此处只剩退出/错误等尚未交付的尾部。
  await deliver(result);
  parentPort.postMessage({ exitCode: result.exitCode });
} catch (error) {
  parentPort.postMessage({ failure: { name: error.name, message: error.message, code: error.code, stack: error.stack } });
} finally {
  try { filesystem.close(); }
  finally { ownedGitClient.close(); linuxClient.close(); parentPort.close(); }
}
