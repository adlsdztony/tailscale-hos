#include <dlfcn.h>
#include <cstdint>
#include <string>

#include <hilog/log.h>
#include <napi/native_api.h>
#include <network/netmanager/net_connection.h>

namespace {
constexpr unsigned int HOS_LOG_DOMAIN = 0x0000;
constexpr const char *HOS_LOG_TAG = "TailscaleNative";

using GoVersionFn = char *(*)();
using GoProbeTunFdFn = int (*)(int);
using GoStartFn = char *(*)(int, const char *, const char *, int, const char *);
using GoStatusFn = char *(*)();
using GoWaitStatusFn = char *(*)(unsigned long long, int);
using GoReplaceTunFdFn = char *(*)(int);
using GoDetachTunFdFn = char *(*)();
using GoUpdateUnderlayFn = char *(*)(int);
using GoSetExitNodeFn = char *(*)(const char *);
using GoStopFn = void (*)();
using GoFreeFn = void (*)(char *);

struct GoApi {
    void *handle = nullptr;
    GoVersionFn version = nullptr;
    GoProbeTunFdFn probeTunFd = nullptr;
    GoStartFn start = nullptr;
    GoStatusFn status = nullptr;
    GoWaitStatusFn waitStatus = nullptr;
    GoReplaceTunFdFn replaceTunFd = nullptr;
    GoDetachTunFdFn detachTunFd = nullptr;
    GoUpdateUnderlayFn updateUnderlay = nullptr;
    GoSetExitNodeFn setExitNode = nullptr;
    GoStopFn stop = nullptr;
    GoFreeFn freeValue = nullptr;
    std::string error;
};

GoApi &GetGoApi() {
    static GoApi api;
    static bool initialized = false;
    if (initialized) {
        return api;
    }
    initialized = true;

    api.handle = dlopen("libtailscale_go.so", RTLD_NOW | RTLD_LOCAL);
    if (api.handle == nullptr) {
        const char *error = dlerror();
        api.error = error == nullptr ? "unknown dlopen error" : error;
        return api;
    }

    api.version = reinterpret_cast<GoVersionFn>(dlsym(api.handle, "HosTailscaleVersion"));
    api.probeTunFd = reinterpret_cast<GoProbeTunFdFn>(dlsym(api.handle, "HosTailscaleProbeTunFd"));
    api.start = reinterpret_cast<GoStartFn>(dlsym(api.handle, "HosTailscaleStart"));
    api.status = reinterpret_cast<GoStatusFn>(dlsym(api.handle, "HosTailscaleStatus"));
    api.waitStatus = reinterpret_cast<GoWaitStatusFn>(dlsym(api.handle, "HosTailscaleWaitStatus"));
    api.replaceTunFd = reinterpret_cast<GoReplaceTunFdFn>(dlsym(api.handle, "HosTailscaleReplaceTunFd"));
    api.detachTunFd = reinterpret_cast<GoDetachTunFdFn>(dlsym(api.handle, "HosTailscaleDetachTunFd"));
    api.updateUnderlay = reinterpret_cast<GoUpdateUnderlayFn>(dlsym(api.handle, "HosTailscaleUpdateUnderlay"));
    api.setExitNode = reinterpret_cast<GoSetExitNodeFn>(dlsym(api.handle, "HosTailscaleSetExitNode"));
    api.stop = reinterpret_cast<GoStopFn>(dlsym(api.handle, "HosTailscaleStop"));
    api.freeValue = reinterpret_cast<GoFreeFn>(dlsym(api.handle, "HosTailscaleFree"));
    if (api.version == nullptr || api.probeTunFd == nullptr || api.start == nullptr ||
        api.status == nullptr || api.waitStatus == nullptr || api.replaceTunFd == nullptr || api.updateUnderlay == nullptr ||
        api.setExitNode == nullptr || api.detachTunFd == nullptr ||
        api.stop == nullptr || api.freeValue == nullptr) {
        const char *error = dlerror();
        api.error = error == nullptr ? "missing Go bridge symbols" : error;
    }
    return api;
}

bool GetString(napi_env env, napi_value value, std::string &result) {
    size_t size = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &size) != napi_ok) {
        return false;
    }
    result.resize(size + 1);
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &result[0], result.size(), &copied) != napi_ok) {
        return false;
    }
    result.resize(copied);
    return true;
}

napi_value GetGoVersion(napi_env env, napi_callback_info info) {
    GoApi &api = GetGoApi();
    std::string versionText;
    if (!api.error.empty()) {
        versionText = "Go load failed: " + api.error;
    } else {
        char *version = api.version();
        versionText = version;
        api.freeValue(version);
    }

    napi_value result;
    napi_create_string_utf8(env, versionText.c_str(), NAPI_AUTO_LENGTH, &result);
    OH_LOG_Print(LOG_APP, LOG_INFO, HOS_LOG_DOMAIN, HOS_LOG_TAG,
                 "Go bridge result: %{public}s", versionText.c_str());
    return result;
}

napi_value ProbeTunFd(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    int32_t fd = -1;
    GoApi &api = GetGoApi();
    bool valid = api.error.empty() && argc == 1 &&
                 napi_get_value_int32(env, argv[0], &fd) == napi_ok &&
                 api.probeTunFd(fd) == 1;

    OH_LOG_Print(LOG_APP, valid ? LOG_INFO : LOG_ERROR, HOS_LOG_DOMAIN, HOS_LOG_TAG,
                 "TUN fd %{public}d probe: %{public}s", fd, valid ? "valid" : "invalid");

    napi_value result;
    napi_get_boolean(env, valid, &result);
    return result;
}

napi_value GetDefaultNetId(napi_env env, napi_callback_info info) {
    NetConn_NetHandle handle = {.netId = -1};
    int32_t resultCode = OH_NetConn_GetDefaultNet(&handle);
    if (resultCode != 0) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, HOS_LOG_DOMAIN, HOS_LOG_TAG,
                     "OH_NetConn_GetDefaultNet failed: %{public}d", resultCode);
        handle.netId = -1;
    } else {
        OH_LOG_Print(LOG_APP, LOG_INFO, HOS_LOG_DOMAIN, HOS_LOG_TAG,
                     "Captured underlay network ID %{public}d", handle.netId);
    }
    napi_value value;
    napi_create_int32(env, handle.netId, &value);
    return value;
}

napi_value StartTailscale(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value argv[5];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    int32_t fd = -1;
    std::string stateDir;
    std::string authKey;
    std::string hostname;
    int32_t underlayNetId = -1;
    GoApi &api = GetGoApi();
    std::string errorText;
    if (!api.error.empty()) {
        errorText = api.error;
    } else if (argc != 5 || napi_get_value_int32(env, argv[0], &fd) != napi_ok ||
               !GetString(env, argv[1], stateDir) || !GetString(env, argv[2], authKey) ||
               napi_get_value_int32(env, argv[3], &underlayNetId) != napi_ok || !GetString(env, argv[4], hostname)) {
        errorText = "invalid startTailscale arguments";
    } else {
        char *goError = api.start(fd, stateDir.c_str(), authKey.c_str(), underlayNetId, hostname.c_str());
        errorText = goError;
        api.freeValue(goError);
    }

    OH_LOG_Print(LOG_APP, errorText.empty() ? LOG_INFO : LOG_ERROR, HOS_LOG_DOMAIN, HOS_LOG_TAG,
                 "Tailscale core start: %{public}s", errorText.empty() ? "ok" : errorText.c_str());
    napi_value result;
    napi_create_string_utf8(env, errorText.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value GetTailscaleStatus(napi_env env, napi_callback_info info) {
    GoApi &api = GetGoApi();
    std::string statusText;
    if (!api.error.empty()) {
        statusText = "{\"backendState\":\"Error\",\"error\":\"Go library is unavailable\"}";
    } else {
        char *status = api.status();
        statusText = status;
        api.freeValue(status);
    }
    napi_value result;
    napi_create_string_utf8(env, statusText.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

struct WaitStatusWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    uint64_t afterSequence = 0;
    int32_t timeoutMillis = 60000;
    std::string statusText;
    std::string errorText;
};

void ExecuteWaitStatus(napi_env env, void *data) {
    auto *work = static_cast<WaitStatusWork *>(data);
    GoApi &api = GetGoApi();
    if (!api.error.empty()) {
        work->errorText = api.error;
        return;
    }
    char *status = api.waitStatus(work->afterSequence, work->timeoutMillis);
    if (status == nullptr) {
        work->errorText = "Go status wait returned no data";
        return;
    }
    work->statusText = status;
    api.freeValue(status);
}

void CompleteWaitStatus(napi_env env, napi_status status, void *data) {
    auto *work = static_cast<WaitStatusWork *>(data);
    if (status == napi_ok && work->errorText.empty()) {
        napi_value value;
        napi_create_string_utf8(env, work->statusText.c_str(), NAPI_AUTO_LENGTH, &value);
        napi_resolve_deferred(env, work->deferred, value);
    } else {
        const std::string message = work->errorText.empty() ? "Native status wait failed" : work->errorText;
        napi_value messageValue;
        napi_value errorValue;
        napi_create_string_utf8(env, message.c_str(), NAPI_AUTO_LENGTH, &messageValue);
        napi_create_error(env, nullptr, messageValue, &errorValue);
        napi_reject_deferred(env, work->deferred, errorValue);
    }
    napi_delete_async_work(env, work->work);
    delete work;
}

napi_value WaitTailscaleStatus(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    int64_t afterSequence = 0;
    int32_t timeoutMillis = 60000;
    if (argc != 2 || napi_get_value_int64(env, argv[0], &afterSequence) != napi_ok ||
        napi_get_value_int32(env, argv[1], &timeoutMillis) != napi_ok || afterSequence < 0 || timeoutMillis < 0) {
        napi_throw_type_error(env, nullptr, "waitTailscaleStatus expects a sequence and non-negative timeout");
        return nullptr;
    }

    auto *work = new WaitStatusWork();
    work->afterSequence = static_cast<uint64_t>(afterSequence);
    work->timeoutMillis = timeoutMillis;

    napi_value promise;
    if (napi_create_promise(env, &work->deferred, &promise) != napi_ok) {
        delete work;
        napi_throw_error(env, nullptr, "Unable to create status wait promise");
        return nullptr;
    }

    napi_value resourceName;
    napi_create_string_utf8(env, "TailscaleStatusWait", NAPI_AUTO_LENGTH, &resourceName);
    if (napi_create_async_work(env, nullptr, resourceName, ExecuteWaitStatus, CompleteWaitStatus,
                               work, &work->work) != napi_ok ||
        napi_queue_async_work(env, work->work) != napi_ok) {
        if (work->work != nullptr) {
            napi_delete_async_work(env, work->work);
        }
        delete work;
        napi_throw_error(env, nullptr, "Unable to queue native status wait");
        return nullptr;
    }
    return promise;
}

napi_value DetachTailscaleTunFd(napi_env env, napi_callback_info info) {
    GoApi &api = GetGoApi();
    std::string errorText = api.error;
    if (errorText.empty()) {
        char *goError = api.detachTunFd();
        errorText = goError;
        api.freeValue(goError);
    }
    napi_value result;
    napi_create_string_utf8(env, errorText.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value ReplaceTailscaleTunFd(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    int32_t fd = -1;
    GoApi &api = GetGoApi();
    std::string errorText;
    if (!api.error.empty()) {
        errorText = api.error;
    } else if (argc != 1 || napi_get_value_int32(env, argv[0], &fd) != napi_ok) {
        errorText = "invalid replaceTailscaleTunFd argument";
    } else {
        char *goError = api.replaceTunFd(fd);
        errorText = goError;
        api.freeValue(goError);
    }
    napi_value result;
    napi_create_string_utf8(env, errorText.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value UpdateTailscaleUnderlay(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    int32_t netId = -2;
    GoApi &api = GetGoApi();
    std::string errorText;
    if (!api.error.empty()) {
        errorText = api.error;
    } else if (argc != 1 || napi_get_value_int32(env, argv[0], &netId) != napi_ok || netId < -1) {
        errorText = "invalid updateTailscaleUnderlay argument";
    } else {
        char *goError = api.updateUnderlay(netId);
        errorText = goError;
        api.freeValue(goError);
    }
    napi_value result;
    napi_create_string_utf8(env, errorText.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value SetTailscaleExitNode(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);

    std::string stableId;
    GoApi &api = GetGoApi();
    std::string errorText;
    if (!api.error.empty()) {
        errorText = api.error;
    } else if (argc != 1 || !GetString(env, argv[0], stableId)) {
        errorText = "invalid setTailscaleExitNode argument";
    } else {
        char *goError = api.setExitNode(stableId.c_str());
        errorText = goError;
        api.freeValue(goError);
    }
    napi_value result;
    napi_create_string_utf8(env, errorText.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value StopTailscale(napi_env env, napi_callback_info info) {
    GoApi &api = GetGoApi();
    if (api.error.empty()) {
        api.stop();
    }
    napi_value result;
    napi_get_undefined(env, &result);
    return result;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor properties[] = {
        {"getGoVersion", nullptr, GetGoVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"probeTunFd", nullptr, ProbeTunFd, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getDefaultNetId", nullptr, GetDefaultNetId, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startTailscale", nullptr, StartTailscale, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getTailscaleStatus", nullptr, GetTailscaleStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"waitTailscaleStatus", nullptr, WaitTailscaleStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"replaceTailscaleTunFd", nullptr, ReplaceTailscaleTunFd, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"detachTailscaleTunFd", nullptr, DetachTailscaleTunFd, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"updateTailscaleUnderlay", nullptr, UpdateTailscaleUnderlay, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTailscaleExitNode", nullptr, SetTailscaleExitNode, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopTailscale", nullptr, StopTailscale, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(properties) / sizeof(properties[0]), properties);
    return exports;
}
} // namespace

static napi_module module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "hos_tailscale",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

extern "C" __attribute__((constructor)) void RegisterHosTailscaleModule() {
    napi_module_register(&module);
}
