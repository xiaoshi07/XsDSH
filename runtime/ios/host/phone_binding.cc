#include "phone_binding.h"
#include <node.h>
#include <node_api.h>
#include <array>
#include <cstring>
#include <mutex>
#include <string>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <vector>

namespace {
// Never destroyed: an engine thread can still retire its environment (RetireEnvironment) while
// the process exits and runs static destructors.
std::mutex& mutex = *new std::mutex();
std::string& generation = *new std::string();
std::array<char, 65> secret{};
bool available = false;
void Wipe() {
  volatile char* bytes = secret.data();
  for (size_t i = 0; i < secret.size(); ++i) bytes[i] = 0;
  available = false;
}
bool Hex(char value) {
  return (value >= '0' && value <= '9') || (value >= 'a' && value <= 'f');
}
void RetireEnvironment(void* value) {
  auto* run = static_cast<std::string*>(value);
  dsh_ios_phone_clear(run->c_str());
  delete run;
}
napi_value Consume(napi_env env, napi_callback_info info) {
  napi_value argument;
  size_t count = 1, size = 0;
  std::array<char, 37> run{};
  if (napi_get_cb_info(env, info, &count, &argument, nullptr, nullptr) != napi_ok || count != 1 ||
      napi_get_value_string_utf8(env, argument, nullptr, 0, &size) != napi_ok || size != 36 ||
      napi_get_value_string_utf8(env, argument, run.data(), run.size(), &size) != napi_ok) {
    napi_throw_error(env, "ERR_IOS_PHONE_GENERATION", "Invalid phone generation"); return nullptr;
  }
  std::lock_guard<std::mutex> lock(mutex);
  if (!available || generation != run.data()) {
    napi_throw_error(env, "ERR_IOS_PHONE_RETIRED", "Phone bootstrap absent, consumed or retired"); return nullptr;
  }
  napi_value token;
  if (napi_create_string_utf8(env, secret.data(), 64, &token) != napi_ok) return nullptr;
  auto* owner = new std::string(generation);
  if (napi_add_env_cleanup_hook(env, RetireEnvironment, owner) != napi_ok) { delete owner; return nullptr; }
  Wipe(); // one-shot native copy; V8/Swift keep only their in-memory copies
  return token;
}
napi_value Initialize(napi_env env, napi_value exports) {
  napi_value consume;
  if (napi_create_function(env, "consume", NAPI_AUTO_LENGTH, Consume, nullptr, &consume) != napi_ok ||
      napi_set_named_property(env, exports, "consume", consume) != napi_ok) return nullptr;
  return exports;
}
napi_module module = {NAPI_MODULE_VERSION, node::ModuleFlags::kLinked,
  "runtime/ios/host/phone_binding.cc", Initialize, "dsh_ios_phone", nullptr, {nullptr, nullptr, nullptr, nullptr}};
} // namespace

extern "C" __attribute__((visibility("default")))
int dsh_ios_phone_arm(const char* run_id, const char* token) {
  if (run_id == nullptr || token == nullptr || strnlen(run_id, 37) != 36 || strnlen(token, 65) != 64) return 1;
  for (size_t i = 0; i < 36; ++i) {
    if (i == 8 || i == 13 || i == 18 || i == 23) { if (run_id[i] != '-') return 1; }
    else if (!Hex(run_id[i])) return 1;
  }
  for (size_t i = 0; i < 64; ++i) if (!Hex(token[i])) return 1;
  std::lock_guard<std::mutex> lock(mutex);
  if (!generation.empty()) return 1;
  generation = run_id;
  std::memcpy(secret.data(), token, 64);
  available = true;
  return 0;
}
extern "C" __attribute__((visibility("default")))
void dsh_ios_phone_clear(const char* run_id) {
  if (run_id == nullptr) return;
  std::lock_guard<std::mutex> lock(mutex);
  if (generation != run_id) return; // delayed old owner cannot clear a new generation
  Wipe(); generation.clear();
}

// ---- XsDSH native exec bridge (linked N-API module "dsh_ios_exec") ---------
namespace {
constexpr size_t kExecMaxCapture = 4 * 1024 * 1024;
constexpr int kExecTimeoutSeconds = 120;

std::string ExecFindJbroot() {
  const char* base = "/var/containers/Bundle/Application";
  DIR* dir = opendir(base);
  if (dir == nullptr) return std::string();
  std::string result;
  while (struct dirent* entry = readdir(dir)) {
    if (std::strncmp(entry->d_name, ".jbroot-", 8) != 0) continue;
    std::string candidate = std::string(base) + "/" + entry->d_name;
    struct stat info;
    if (stat(candidate.c_str(), &info) == 0 && S_ISDIR(info.st_mode)) { result = candidate; break; }
  }
  closedir(dir);
  return result;
}

bool ExecFileExists(const std::string& path) {
  struct stat info;
  return stat(path.c_str(), &info) == 0;
}

std::string ExecReadString(napi_env env, napi_value value) {
  size_t length = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) return std::string();
  std::string out(length, '\0');
  size_t copied = 0;
  if (napi_get_value_string_utf8(env, value, out.data(), length + 1, &copied) != napi_ok) return std::string();
  out.resize(copied);
  return out;
}

napi_value ExecMakeString(napi_env env, const std::string& value) {
  napi_value out;
  napi_create_string_utf8(env, value.data(), value.size(), &out);
  return out;
}

napi_value ExecRun(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1];
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc != 1) {
    napi_throw_error(env, "ERR_IOS_EXEC_ARGV", "run(command) expects one string");
    return nullptr;
  }
  napi_valuetype type;
  napi_typeof(env, argv[0], &type);
  if (type != napi_string) {
    napi_throw_error(env, "ERR_IOS_EXEC_ARGV", "run(command) expects a string");
    return nullptr;
  }
  std::string command = ExecReadString(env, argv[0]);
  std::string jbroot = ExecFindJbroot();
  if (jbroot.empty()) {
    napi_throw_error(env, "ERR_IOS_EXEC_JBROOT", "no .jbroot-* directory under /var/containers/Bundle/Application");
    return nullptr;
  }
  std::string sudo = jbroot + "/usr/bin/sudo";
  if (!ExecFileExists(sudo)) {
    const std::string message = "sudo not found at " + sudo;
    napi_throw_error(env, "ERR_IOS_EXEC_SUDO", message.c_str());
    return nullptr;
  }
  const std::string shell = ExecFileExists(jbroot + "/rootfs/bin/sh") ? "/rootfs/bin/sh" : "/bin/sh";

  std::vector<std::string> parts = {sudo, "-n", shell, "-c", command};
  std::vector<char*> cargv;
  for (auto& part : parts) cargv.push_back(const_cast<char*>(part.c_str()));
  cargv.push_back(nullptr);
  const char* envp[] = {
      "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
      "HOME=/var/root",
      "TERM=dumb",
      "LC_ALL=C.UTF-8",
      nullptr,
  };

  int out_pipe[2] = {-1, -1};
  int err_pipe[2] = {-1, -1};
  if (pipe(out_pipe) != 0 || pipe(err_pipe) != 0) {
    if (out_pipe[0] >= 0) { close(out_pipe[0]); close(out_pipe[1]); }
    const std::string message = std::string("pipe failed: ") + std::strerror(errno);
    napi_throw_error(env, "ERR_IOS_EXEC_PIPE", message.c_str());
    return nullptr;
  }
  int devnull = open("/dev/null", O_RDONLY);
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_adddup2(&actions, out_pipe[1], STDOUT_FILENO);
  posix_spawn_file_actions_adddup2(&actions, err_pipe[1], STDERR_FILENO);
  posix_spawn_file_actions_addclose(&actions, out_pipe[0]);
  posix_spawn_file_actions_addclose(&actions, out_pipe[1]);
  posix_spawn_file_actions_addclose(&actions, err_pipe[0]);
  posix_spawn_file_actions_addclose(&actions, err_pipe[1]);
  if (devnull >= 0) {
    posix_spawn_file_actions_adddup2(&actions, devnull, STDIN_FILENO);
    posix_spawn_file_actions_addclose(&actions, devnull);
  }
  pid_t pid = 0;
  int spawn_error = posix_spawn(&pid, sudo.c_str(), &actions, nullptr, cargv.data(), const_cast<char* const*>(envp));
  posix_spawn_file_actions_destroy(&actions);
  if (devnull >= 0) close(devnull);
  close(out_pipe[1]);
  close(err_pipe[1]);
  if (spawn_error != 0) {
    close(out_pipe[0]);
    close(err_pipe[0]);
    const std::string message = std::string("posix_spawn failed: ") + std::strerror(spawn_error);
    napi_throw_error(env, "ERR_IOS_EXEC_SPAWN", message.c_str());
    return nullptr;
  }

  std::string out;
  std::string err;
  bool open_out = true;
  bool open_err = true;
  const time_t started = time(nullptr);
  char buffer[16384];
  bool timed_out = false;
  while (open_out || open_err) {
    if (time(nullptr) - started > kExecTimeoutSeconds) { timed_out = true; kill(pid, SIGKILL); break; }
    struct pollfd pfds[2];
    nfds_t count = 0;
    int which[2] = {0, 0};
    if (open_out) { pfds[count].fd = out_pipe[0]; pfds[count].events = POLLIN; pfds[count].revents = 0; which[count] = 0; count++; }
    if (open_err) { pfds[count].fd = err_pipe[0]; pfds[count].events = POLLIN; pfds[count].revents = 0; which[count] = 1; count++; }
    int ready = poll(pfds, count, 1000);
    if (ready < 0) { if (errno == EINTR) continue; break; }
    if (ready == 0) continue;
    for (nfds_t i = 0; i < count; ++i) {
      if (!(pfds[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
      ssize_t got = read(pfds[i].fd, buffer, sizeof(buffer));
      if (got > 0) {
        std::string& target = which[i] == 0 ? out : err;
        if (target.size() < kExecMaxCapture) target.append(buffer, static_cast<size_t>(got));
      } else if (got == 0) {
        if (which[i] == 0) { close(out_pipe[0]); open_out = false; } else { close(err_pipe[0]); open_err = false; }
      } else if (errno != EINTR && errno != EAGAIN) {
        if (which[i] == 0) { close(out_pipe[0]); open_out = false; } else { close(err_pipe[0]); open_err = false; }
      }
    }
  }
  if (open_out) close(out_pipe[0]);
  if (open_err) close(err_pipe[0]);
  int status = 0;
  waitpid(pid, &status, 0);
  int exit_code = 1;
  if (timed_out) exit_code = 124;
  else if (WIFEXITED(status)) exit_code = WEXITSTATUS(status);
  else if (WIFSIGNALED(status)) exit_code = 128 + WTERMSIG(status);
  if (timed_out) err += "\nsudo: command timed out after 120s\n";

  napi_value result;
  napi_create_object(env, &result);
  napi_set_named_property(env, result, "stdout", ExecMakeString(env, out));
  napi_set_named_property(env, result, "stderr", ExecMakeString(env, err));
  napi_value code;
  napi_create_int32(env, exit_code, &code);
  napi_set_named_property(env, result, "exitCode", code);
  return result;
}

napi_value ExecJbroot(napi_env env, napi_callback_info info) {
  std::string jbroot = ExecFindJbroot();
  napi_value out;
  napi_create_string_utf8(env, jbroot.data(), jbroot.size(), &out);
  return out;
}

napi_value ExecRunWithPassword(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc != 2) {
    napi_throw_error(env, "ERR_IOS_EXEC_ARGV", "runWithPassword(password, command) expects two strings");
    return nullptr;
  }
  std::string password = ExecReadString(env, argv[0]);
  std::string command = ExecReadString(env, argv[1]);
  std::string jbroot = ExecFindJbroot();
  if (jbroot.empty()) {
    napi_throw_error(env, "ERR_IOS_EXEC_JBROOT", "no .jbroot-* directory under /var/containers/Bundle/Application");
    return nullptr;
  }
  std::string sudo = jbroot + "/usr/bin/sudo";
  if (!ExecFileExists(sudo)) {
    const std::string message = "sudo not found at " + sudo;
    napi_throw_error(env, "ERR_IOS_EXEC_SUDO", message.c_str());
    return nullptr;
  }
  const std::string shell = ExecFileExists(jbroot + "/rootfs/bin/sh") ? "/rootfs/bin/sh" : "/bin/sh";

  std::vector<std::string> parts = {sudo, "-S", "-k", "-p", "", shell, "-c", command};
  std::vector<char*> cargv;
  for (auto& part : parts) cargv.push_back(const_cast<char*>(part.c_str()));
  cargv.push_back(nullptr);
  const char* envp[] = {
      "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
      "HOME=/var/root",
      "TERM=dumb",
      "LC_ALL=C.UTF-8",
      nullptr,
  };

  int in_pipe[2] = {-1, -1};
  int out_pipe[2] = {-1, -1};
  int err_pipe[2] = {-1, -1};
  if (pipe(in_pipe) != 0 || pipe(out_pipe) != 0 || pipe(err_pipe) != 0) {
    if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
    if (out_pipe[0] >= 0) { close(out_pipe[0]); close(out_pipe[1]); }
    const std::string message = std::string("pipe failed: ") + std::strerror(errno);
    napi_throw_error(env, "ERR_IOS_EXEC_PIPE", message.c_str());
    return nullptr;
  }
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_adddup2(&actions, in_pipe[0], STDIN_FILENO);
  posix_spawn_file_actions_adddup2(&actions, out_pipe[1], STDOUT_FILENO);
  posix_spawn_file_actions_adddup2(&actions, err_pipe[1], STDERR_FILENO);
  posix_spawn_file_actions_addclose(&actions, in_pipe[0]);
  posix_spawn_file_actions_addclose(&actions, in_pipe[1]);
  posix_spawn_file_actions_addclose(&actions, out_pipe[0]);
  posix_spawn_file_actions_addclose(&actions, out_pipe[1]);
  posix_spawn_file_actions_addclose(&actions, err_pipe[0]);
  posix_spawn_file_actions_addclose(&actions, err_pipe[1]);
  pid_t pid = 0;
  int spawn_error = posix_spawn(&pid, sudo.c_str(), &actions, nullptr, cargv.data(), const_cast<char* const*>(envp));
  posix_spawn_file_actions_destroy(&actions);
  close(in_pipe[0]);
  close(out_pipe[1]);
  close(err_pipe[1]);
  if (spawn_error != 0) {
    close(in_pipe[1]);
    close(out_pipe[0]);
    close(err_pipe[0]);
    const std::string message = std::string("posix_spawn failed: ") + std::strerror(spawn_error);
    napi_throw_error(env, "ERR_IOS_EXEC_SPAWN", message.c_str());
    return nullptr;
  }
  std::string input = password + "\n";
  size_t written = 0;
  while (written < input.size()) {
    ssize_t n = write(in_pipe[1], input.data() + written, input.size() - written);
    if (n > 0) written += static_cast<size_t>(n);
    else if (n < 0 && errno == EINTR) continue;
    else break;
  }
  close(in_pipe[1]);

  std::string out;
  std::string err;
  bool open_out = true;
  bool open_err = true;
  const time_t started = time(nullptr);
  char buffer[16384];
  bool timed_out = false;
  while (open_out || open_err) {
    if (time(nullptr) - started > kExecTimeoutSeconds) { timed_out = true; kill(pid, SIGKILL); break; }
    struct pollfd pfds[2];
    nfds_t count = 0;
    int which[2] = {0, 0};
    if (open_out) { pfds[count].fd = out_pipe[0]; pfds[count].events = POLLIN; pfds[count].revents = 0; which[count] = 0; count++; }
    if (open_err) { pfds[count].fd = err_pipe[0]; pfds[count].events = POLLIN; pfds[count].revents = 0; which[count] = 1; count++; }
    int ready = poll(pfds, count, 1000);
    if (ready < 0) { if (errno == EINTR) continue; break; }
    if (ready == 0) continue;
    for (nfds_t i = 0; i < count; ++i) {
      if (!(pfds[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
      ssize_t got = read(pfds[i].fd, buffer, sizeof(buffer));
      if (got > 0) {
        std::string& target = which[i] == 0 ? out : err;
        if (target.size() < kExecMaxCapture) target.append(buffer, static_cast<size_t>(got));
      } else if (got == 0) {
        if (which[i] == 0) { close(out_pipe[0]); open_out = false; } else { close(err_pipe[0]); open_err = false; }
      } else if (errno != EINTR && errno != EAGAIN) {
        if (which[i] == 0) { close(out_pipe[0]); open_out = false; } else { close(err_pipe[0]); open_err = false; }
      }
    }
  }
  if (open_out) close(out_pipe[0]);
  if (open_err) close(err_pipe[0]);
  int status = 0;
  waitpid(pid, &status, 0);
  int exit_code = 1;
  if (timed_out) exit_code = 124;
  else if (WIFEXITED(status)) exit_code = WEXITSTATUS(status);
  else if (WIFSIGNALED(status)) exit_code = 128 + WTERMSIG(status);
  if (timed_out) err += "\nsudo: command timed out after 120s\n";

  napi_value result;
  napi_create_object(env, &result);
  napi_set_named_property(env, result, "stdout", ExecMakeString(env, out));
  napi_set_named_property(env, result, "stderr", ExecMakeString(env, err));
  napi_value code;
  napi_create_int32(env, exit_code, &code);
  napi_set_named_property(env, result, "exitCode", code);
  return result;
}

napi_value ExecInitialize(napi_env env, napi_value exports) {
  napi_value run, runWithPassword, jbroot;
  if (napi_create_function(env, "run", NAPI_AUTO_LENGTH, ExecRun, nullptr, &run) != napi_ok ||
      napi_set_named_property(env, exports, "run", run) != napi_ok) return nullptr;
  if (napi_create_function(env, "runWithPassword", NAPI_AUTO_LENGTH, ExecRunWithPassword, nullptr, &runWithPassword) != napi_ok ||
      napi_set_named_property(env, exports, "runWithPassword", runWithPassword) != napi_ok) return nullptr;
  if (napi_create_function(env, "jbroot", NAPI_AUTO_LENGTH, ExecJbroot, nullptr, &jbroot) != napi_ok ||
      napi_set_named_property(env, exports, "jbroot", jbroot) != napi_ok) return nullptr;
  return exports;
}

napi_module exec_module = {NAPI_MODULE_VERSION, node::ModuleFlags::kLinked,
  "runtime/ios/host/phone_binding.cc", ExecInitialize, "dsh_ios_exec", nullptr, {nullptr, nullptr, nullptr, nullptr}};
} // namespace

void RegisterPhoneBinding() { napi_module_register(&module); napi_module_register(&exec_module); }

