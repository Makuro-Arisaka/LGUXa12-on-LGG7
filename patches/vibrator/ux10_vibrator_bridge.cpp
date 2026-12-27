typedef signed char int8_t;
typedef unsigned char uint8_t;
typedef int int32_t;
typedef unsigned int uint32_t;
typedef long int64_t;
typedef unsigned long uint64_t;
typedef unsigned long size_t;

extern "C" {
// Bionic / libc
void __libc_init(void* raw_args, void (*onexit)(void), int (*slingshot)(int, char**, char**), void* structors);
void* malloc(size_t size);
void free(void* ptr);
void* memset(void* s, int c, size_t n);
void* memcpy(void* dst, const void* src, size_t n);
size_t strlen(const char* s);
int strcmp(const char* a, const char* b);
int usleep(unsigned int usec);
int printf(const char* fmt, ...);
int __android_log_print(int prio, const char* tag, const char* fmt, ...);

// libbinder_ndk
struct AIBinder;
struct AIBinder_Class;
struct AParcel;
struct AStatus;
typedef int32_t binder_status_t;
typedef int32_t binder_exception_t;
typedef uint32_t transaction_code_t;
typedef uint32_t binder_flags_t;

typedef void* (*AIBinder_Class_onCreate)(void* args);
typedef void (*AIBinder_Class_onDestroy)(void* userData);
typedef binder_status_t (*AIBinder_Class_onTransact)(
    AIBinder* binder, transaction_code_t code, const AParcel* in, AParcel* out);
typedef bool (*AParcel_byteArrayAllocator)(void* arrayData, int32_t length, int8_t** outBuffer);

AIBinder_Class* AIBinder_Class_define(
    const char* interfaceDescriptor,
    AIBinder_Class_onCreate onCreate,
    AIBinder_Class_onDestroy onDestroy,
    AIBinder_Class_onTransact onTransact);
AIBinder* AIBinder_new(const AIBinder_Class* clazz, void* args);
binder_status_t AIBinder_setExtension(AIBinder* binder, AIBinder* ext);
void AIBinder_markVintfStability(AIBinder* binder);
void AIBinder_decStrong(AIBinder* binder);

binder_status_t AParcel_readInt32(const AParcel* parcel, int32_t* value);
binder_status_t AParcel_readFloat(const AParcel* parcel, float* value);
binder_status_t AParcel_readByte(const AParcel* parcel, int8_t* value);
binder_status_t AParcel_readByteArray(
    const AParcel* parcel, void* arrayData, AParcel_byteArrayAllocator allocator);
binder_status_t AParcel_writeInt32(AParcel* parcel, int32_t value);
binder_status_t AParcel_writeInt32Array(AParcel* parcel, const int32_t* arrayData, int32_t length);
binder_status_t AParcel_writeString(AParcel* parcel, const char* string, int32_t length);
binder_status_t AParcel_writeStatusHeader(AParcel* parcel, const AStatus* status);

AStatus* AStatus_newOk();
AStatus* AStatus_fromExceptionCode(binder_exception_t exception);
void AStatus_delete(AStatus* status);

binder_status_t AServiceManager_addService(AIBinder* binder, const char* instance);
void ABinderProcess_setThreadPoolMaxThreadCount(uint32_t numThreads);
void ABinderProcess_startThreadPool();
void ABinderProcess_joinThreadPool();

// pthread mutex (from Bionic libc.so)
struct pthread_mutex_t { uint8_t opaque[40]; };
int pthread_mutex_lock(pthread_mutex_t* mutex);
int pthread_mutex_unlock(pthread_mutex_t* mutex);

// libhidlbase / libutils mangled C++ ABI helpers
struct LibcxxString {
    uint64_t a;
    uint64_t b;
    uint64_t c;
};

struct RawSp {
    void* ptr;
};

struct HidlParcel {
    uint64_t opaque[32]; // sizeof(android::hardware::Parcel) == 0x88
};

struct HidlStatus {
    uint64_t opaque[8];
};

struct EmptyTransactCb {
    uint64_t opaque[6]; // sizeof(std::__1::function<void(Parcel&)>) == 0x30
};

struct HidlVecU8 {
    const uint8_t* data;
    uint32_t size;
    uint32_t owns;
};

// android::hardware::details::getRawServiceInternal(std::string const&, std::string const&, bool, bool)
RawSp _ZN7android8hardware7details21getRawServiceInternalERKNSt3__112basic_stringIcNS2_11char_traitsIcEENS2_9allocatorIcEEEESA_bb(
    const LibcxxString* descriptor, const LibcxxString* instance, bool retry, bool getStub);

// android::hardware::IInterface::asBinder(android::hardware::IInterface const*)
RawSp _ZN7android8hardware10IInterface8asBinderEPKS1_(const void* iface);

// android::RefBase::decStrong(void const*) const
void _ZNK7android7RefBase9decStrongEPKv(const void* refbase, const void* id);

// android::hardware::Parcel
void _ZN7android8hardware6ParcelC1Ev(HidlParcel* self);
void _ZN7android8hardware6ParcelD1Ev(HidlParcel* self);
int32_t _ZN7android8hardware6Parcel19writeInterfaceTokenEPKc(HidlParcel* self, const char* iface);
int32_t _ZN7android8hardware6Parcel11writeUint32Ej(HidlParcel* self, uint32_t val);
int32_t _ZN7android8hardware6Parcel10writeInt32Ei(HidlParcel* self, int32_t val);
int32_t _ZN7android8hardware6Parcel10writeUint8Eh(HidlParcel* self, uint8_t val);
int32_t _ZN7android8hardware6Parcel11writeBufferEPKvmPm(
    HidlParcel* self, const void* buf, size_t len, size_t* handle);
int32_t _ZN7android8hardware6Parcel19writeEmbeddedBufferEPKvmPmmm(
    HidlParcel* self, const void* buf, size_t len, size_t* handle, size_t parent, size_t parentOffset);
int32_t _ZNK7android8hardware6Parcel10readUint32EPj(const HidlParcel* self, uint32_t* out);
int32_t _ZNK7android8hardware6Parcel9readInt32EPi(const HidlParcel* self, int32_t* out);
int32_t _ZN7android8hardware14readFromParcelEPNS0_6StatusERKNS0_6ParcelE(
    HidlStatus* out, const HidlParcel* parcel);
} // extern "C"

static constexpr int LOG_INFO = 4;
static constexpr int LOG_WARN = 5;
static constexpr int LOG_ERR = 6;
static constexpr const char* LOG_TAG = "ux10_vibrator_bridge";

static constexpr const char* AIDL_VIB_DESC = "android.hardware.vibrator.IVibrator";
static constexpr const char* AIDL_VIB_INSTANCE = "android.hardware.vibrator.IVibrator/default";
static constexpr const char* AIDL_VIB_HASH = "ea8742d6993e1a82917da38b9938e537aa7fcb54";
static constexpr int32_t AIDL_VIB_VERSION = 2;

static constexpr const char* AIDL_LGE_DESC = "android.hardware.lge.vibrator.ILgeVibrator";
static constexpr const char* AIDL_LGE_HASH = "notfrozen";
static constexpr int32_t AIDL_LGE_VERSION = 2;

static constexpr const char* HIDL_VIB_DESC = "android.hardware.vibrator@1.0::IVibrator";
static constexpr const char* HIDL_VIB_EX_DESC = "vendor.lge.hardware.vibrator@1.0::IVibratorEx";
static constexpr const char* HIDL_INSTANCE = "default";

static constexpr binder_exception_t EX_UNSUPPORTED_OPERATION = -7;
static constexpr transaction_code_t TX_GET_INTERFACE_HASH = 0x00fffffe;
static constexpr transaction_code_t TX_GET_INTERFACE_VERSION = 0x00ffffff;
static constexpr int32_t CAP_AMPLITUDE_CONTROL = 4;

// Make libc++ std::__1::string compatible value (non-alternate LE layout)
static void make_libcxx_string(LibcxxString* out, const char* s, bool* heap_allocated) {
    size_t len = strlen(s);
    memset(out, 0, sizeof(*out));
    if (len <= 22) {
        uint8_t* raw = reinterpret_cast<uint8_t*>(out);
        raw[0] = static_cast<uint8_t>(len << 1);
        memcpy(raw + 1, s, len);
        *heap_allocated = false;
    } else {
        size_t cap = (len + 16) & ~static_cast<size_t>(15);
        char* buf = static_cast<char*>(malloc(cap));
        memcpy(buf, s, len + 1);
        out->a = static_cast<uint64_t>(cap) | 1ULL;
        out->b = static_cast<uint64_t>(len);
        out->c = reinterpret_cast<uint64_t>(buf);
        *heap_allocated = true;
    }
}

static void free_libcxx_string(LibcxxString* s, bool heap_allocated) {
    if (heap_allocated && s->c) {
        free(reinterpret_cast<void*>(s->c));
        s->c = 0;
    }
}

// RefBase is virtual base; offset stored at [vtable - 0x18].
static void sp_dec_strong(void* obj, const void* id) {
    if (!obj) return;
    void** vtbl = *reinterpret_cast<void***>(obj);
    int64_t vbase_off = *reinterpret_cast<const int64_t*>(reinterpret_cast<const uint8_t*>(vtbl) - 0x18);
    const void* refbase = reinterpret_cast<const uint8_t*>(obj) + vbase_off;
    _ZNK7android7RefBase9decStrongEPKv(refbase, id);
}

typedef int32_t (*HidlTransactFn)(
    void* self, uint32_t code, const HidlParcel* data, HidlParcel* reply, uint32_t flags, const EmptyTransactCb* cb);

struct HidlClient {
    pthread_mutex_t lock;
    void* vib_iface;
    void* vib_binder;
    void* vib_ex_iface;
    void* vib_ex_binder;
};

static HidlClient g_hidl = {};

static void disconnect_locked(bool is_ex) {
    if (is_ex) {
        if (g_hidl.vib_ex_binder) {
            sp_dec_strong(g_hidl.vib_ex_binder, &g_hidl.vib_ex_binder);
            g_hidl.vib_ex_binder = nullptr;
        }
        if (g_hidl.vib_ex_iface) {
            sp_dec_strong(g_hidl.vib_ex_iface, &g_hidl.vib_ex_iface);
            g_hidl.vib_ex_iface = nullptr;
        }
    } else {
        if (g_hidl.vib_binder) {
            sp_dec_strong(g_hidl.vib_binder, &g_hidl.vib_binder);
            g_hidl.vib_binder = nullptr;
        }
        if (g_hidl.vib_iface) {
            sp_dec_strong(g_hidl.vib_iface, &g_hidl.vib_iface);
            g_hidl.vib_iface = nullptr;
        }
    }
}

// Call mangled C++ functions returning android::sp<T> via ARM64 sret register x8.
static inline void* call_get_raw_service(
    const LibcxxString* descriptor, const LibcxxString* instance, bool retry, bool getStub) {
    void* out = nullptr;
    register void** r8 __asm__("x8") = &out;
    register const LibcxxString* r0 __asm__("x0") = descriptor;
    register const LibcxxString* r1 __asm__("x1") = instance;
    register int r2 __asm__("w2") = retry ? 1 : 0;
    register int r3 __asm__("w3") = getStub ? 1 : 0;
    __asm__ volatile(
        "bl _ZN7android8hardware7details21getRawServiceInternalERKNSt3__112basic_stringIcNS2_11char_traitsIcEENS2_9allocatorIcEEEESA_bb\n"
        : "+r"(r8), "+r"(r0), "+r"(r1), "+r"(r2), "+r"(r3)
        :
        : "x4", "x5", "x6", "x7", "x9", "x10", "x11", "x12", "x13", "x14", "x15",
          "x16", "x17", "x30", "memory", "cc",
          "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
          "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23",
          "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31"
    );
    return out;
}

static inline void* call_as_binder(const void* iface) {
    void* out = nullptr;
    register void** r8 __asm__("x8") = &out;
    register const void* r0 __asm__("x0") = iface;
    __asm__ volatile(
        "bl _ZN7android8hardware10IInterface8asBinderEPKS1_\n"
        : "+r"(r8), "+r"(r0)
        :
        : "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x9", "x10", "x11", "x12",
          "x13", "x14", "x15", "x16", "x17", "x30", "memory", "cc",
          "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
          "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23",
          "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31"
    );
    return out;
}

static bool ensure_connected_locked(bool is_ex) {
    if (is_ex && g_hidl.vib_ex_binder) return true;
    if (!is_ex && g_hidl.vib_binder) return true;

    const char* desc_c = is_ex ? HIDL_VIB_EX_DESC : HIDL_VIB_DESC;
    LibcxxString desc_s, inst_s;
    bool desc_heap = false, inst_heap = false;
    make_libcxx_string(&desc_s, desc_c, &desc_heap);
    make_libcxx_string(&inst_s, HIDL_INSTANCE, &inst_heap);

    void* iface_ptr = call_get_raw_service(&desc_s, &inst_s, false, false);

    free_libcxx_string(&desc_s, desc_heap);
    free_libcxx_string(&inst_s, inst_heap);

    if (!iface_ptr) {
        __android_log_print(LOG_ERR, LOG_TAG, "getRawServiceInternal failed for %s", desc_c);
        return false;
    }

    // BpHwBase layout: [0x0]=IBase vptr, [0x8]=IInterface subobject (virtual base).
    void* binder_ptr = call_as_binder(static_cast<const uint8_t*>(iface_ptr) + 0x8);
    if (!binder_ptr) {
        __android_log_print(LOG_ERR, LOG_TAG, "asBinder returned null for %s", desc_c);
        sp_dec_strong(iface_ptr, &iface_ptr);
        return false;
    }

    if (is_ex) {
        g_hidl.vib_ex_iface = iface_ptr;
        g_hidl.vib_ex_binder = binder_ptr;
    } else {
        g_hidl.vib_iface = iface_ptr;
        g_hidl.vib_binder = binder_ptr;
    }
    __android_log_print(LOG_INFO, LOG_TAG, "Connected HIDL backend %s", desc_c);
    return true;
}

static int32_t hidl_transact_call(bool is_ex, uint32_t code, HidlParcel* data, HidlParcel* reply) {
    pthread_mutex_lock(&g_hidl.lock);
    int32_t err = -1;
    for (int attempt = 0; attempt < 2; ++attempt) {
        if (!ensure_connected_locked(is_ex)) {
            err = -19; // ENODEV
            break;
        }
        void* binder = is_ex ? g_hidl.vib_ex_binder : g_hidl.vib_binder;
        HidlTransactFn fn = reinterpret_cast<HidlTransactFn>(*(*reinterpret_cast<void***>(binder)));
        EmptyTransactCb cb;
        memset(&cb, 0, sizeof(cb));
        err = fn(binder, code, data, reply, 0, &cb);
        if (err == 0) {
            break;
        }
        __android_log_print(LOG_WARN, LOG_TAG, "HIDL transact %s tx=%u failed err=%d (attempt %d)",
                            is_ex ? "IVibratorEx" : "IVibrator", code, err, attempt);
        disconnect_locked(is_ex);
    }
    pthread_mutex_unlock(&g_hidl.lock);
    return err;
}

static int32_t hidl_on(uint32_t ms) {
    HidlParcel data, reply;
    memset(&data, 0, sizeof(data));
    memset(&reply, 0, sizeof(reply));
    _ZN7android8hardware6ParcelC1Ev(&data);
    _ZN7android8hardware6ParcelC1Ev(&reply);

    int32_t rc = _ZN7android8hardware6Parcel19writeInterfaceTokenEPKc(&data, HIDL_VIB_DESC);
    if (rc == 0) rc = _ZN7android8hardware6Parcel11writeUint32Ej(&data, ms);
    if (rc == 0) rc = hidl_transact_call(false, 1 /* on */, &data, &reply);

    int32_t hidl_status = -1;
    if (rc == 0) {
        HidlStatus st;
        memset(&st, 0, sizeof(st));
        rc = _ZN7android8hardware14readFromParcelEPNS0_6StatusERKNS0_6ParcelE(&st, &reply);
        if (rc == 0) {
            uint32_t u = 0;
            if (_ZNK7android8hardware6Parcel10readUint32EPj(&reply, &u) == 0) {
                hidl_status = static_cast<int32_t>(u);
            } else {
                hidl_status = 0;
            }
        }
    }

    _ZN7android8hardware6ParcelD1Ev(&reply);
    _ZN7android8hardware6ParcelD1Ev(&data);
    return (rc == 0) ? hidl_status : rc;
}

static int32_t hidl_off() {
    HidlParcel data, reply;
    memset(&data, 0, sizeof(data));
    memset(&reply, 0, sizeof(reply));
    _ZN7android8hardware6ParcelC1Ev(&data);
    _ZN7android8hardware6ParcelC1Ev(&reply);

    int32_t rc = _ZN7android8hardware6Parcel19writeInterfaceTokenEPKc(&data, HIDL_VIB_DESC);
    if (rc == 0) rc = hidl_transact_call(false, 2 /* off */, &data, &reply);

    int32_t hidl_status = -1;
    if (rc == 0) {
        HidlStatus st;
        memset(&st, 0, sizeof(st));
        rc = _ZN7android8hardware14readFromParcelEPNS0_6StatusERKNS0_6ParcelE(&st, &reply);
        if (rc == 0) {
            uint32_t u = 0;
            if (_ZNK7android8hardware6Parcel10readUint32EPj(&reply, &u) == 0) {
                hidl_status = static_cast<int32_t>(u);
            } else {
                hidl_status = 0;
            }
        }
    }

    _ZN7android8hardware6ParcelD1Ev(&reply);
    _ZN7android8hardware6ParcelD1Ev(&data);
    return (rc == 0) ? hidl_status : rc;
}

static int32_t hidl_set_amplitude(uint8_t amp) {
    HidlParcel data, reply;
    memset(&data, 0, sizeof(data));
    memset(&reply, 0, sizeof(reply));
    _ZN7android8hardware6ParcelC1Ev(&data);
    _ZN7android8hardware6ParcelC1Ev(&reply);

    int32_t rc = _ZN7android8hardware6Parcel19writeInterfaceTokenEPKc(&data, HIDL_VIB_DESC);
    if (rc == 0) rc = _ZN7android8hardware6Parcel10writeUint8Eh(&data, amp);
    if (rc == 0) rc = hidl_transact_call(false, 4 /* setAmplitude */, &data, &reply);

    int32_t hidl_status = -1;
    if (rc == 0) {
        HidlStatus st;
        memset(&st, 0, sizeof(st));
        rc = _ZN7android8hardware14readFromParcelEPNS0_6StatusERKNS0_6ParcelE(&st, &reply);
        if (rc == 0) {
            uint32_t u = 0;
            if (_ZNK7android8hardware6Parcel10readUint32EPj(&reply, &u) == 0) {
                hidl_status = static_cast<int32_t>(u);
            } else {
                hidl_status = 0;
            }
        }
    }

    _ZN7android8hardware6ParcelD1Ev(&reply);
    _ZN7android8hardware6ParcelD1Ev(&data);
    return (rc == 0) ? hidl_status : rc;
}

static int32_t hidl_play_ivt(const uint8_t* ivt, uint32_t len, int32_t effect, int32_t strength) {
    HidlParcel data, reply;
    memset(&data, 0, sizeof(data));
    memset(&reply, 0, sizeof(reply));
    _ZN7android8hardware6ParcelC1Ev(&data);
    _ZN7android8hardware6ParcelC1Ev(&reply);

    HidlVecU8 vec;
    vec.data = ivt;
    vec.size = len;
    vec.owns = 0;
    size_t parent_handle = 0;
    size_t child_handle = 0;

    int32_t rc = _ZN7android8hardware6Parcel19writeInterfaceTokenEPKc(&data, HIDL_VIB_EX_DESC);
    if (rc == 0) rc = _ZN7android8hardware6Parcel11writeBufferEPKvmPm(&data, &vec, 16, &parent_handle);
    if (rc == 0) rc = _ZN7android8hardware6Parcel19writeEmbeddedBufferEPKvmPmmm(
        &data, ivt, len, &child_handle, parent_handle, 0);
    if (rc == 0) rc = _ZN7android8hardware6Parcel10writeInt32Ei(&data, effect);
    if (rc == 0) rc = _ZN7android8hardware6Parcel10writeInt32Ei(&data, strength);
    if (rc == 0) rc = hidl_transact_call(true, 6 /* playEffectWithStrength */, &data, &reply);

    int32_t hidl_status = -1;
    if (rc == 0) {
        HidlStatus st;
        memset(&st, 0, sizeof(st));
        rc = _ZN7android8hardware14readFromParcelEPNS0_6StatusERKNS0_6ParcelE(&st, &reply);
        if (rc == 0) {
            uint32_t u = 0;
            if (_ZNK7android8hardware6Parcel10readUint32EPj(&reply, &u) == 0) {
                hidl_status = static_cast<int32_t>(u);
            } else {
                hidl_status = 0;
            }
        }
    }

    _ZN7android8hardware6ParcelD1Ev(&reply);
    _ZN7android8hardware6ParcelD1Ev(&data);
    return (rc == 0) ? hidl_status : rc;
}

static uint8_t float_amp_to_u8(float amp) {
    if (amp <= 0.0f) return 0;
    if (amp >= 1.0f) return 255;
    int v = static_cast<int>(amp * 255.0f + 0.5f);
    if (v < 1) v = 1;
    if (v > 255) v = 255;
    return static_cast<uint8_t>(v);
}

static binder_status_t write_ok(AParcel* out) {
    AStatus* st = AStatus_newOk();
    binder_status_t rc = AParcel_writeStatusHeader(out, st);
    AStatus_delete(st);
    return rc;
}

static binder_status_t write_unsupported(AParcel* out) {
    AStatus* st = AStatus_fromExceptionCode(EX_UNSUPPORTED_OPERATION);
    binder_status_t rc = AParcel_writeStatusHeader(out, st);
    AStatus_delete(st);
    return rc;
}

static binder_status_t write_empty_i32_array(AParcel* out) {
    binder_status_t rc = write_ok(out);
    if (rc != 0) return rc;
    int32_t dummy = 0;
    return AParcel_writeInt32Array(out, &dummy, 0);
}

static int32_t effect_to_duration_ms(int32_t effect) {
    switch (effect) {
        case 0: return 15;  // CLICK
        case 1: return 45;  // DOUBLE_CLICK
        case 2: return 10;  // TICK
        case 3: return 20;  // THUD
        case 4: return 15;  // POP
        case 5: return 35;  // HEAVY_CLICK
        default: return 20;
    }
}

struct ByteBuf {
    int8_t* ptr;
    int32_t len;
};

static bool byte_array_alloc(void* arrayData, int32_t length, int8_t** outBuffer) {
    ByteBuf* bb = static_cast<ByteBuf*>(arrayData);
    if (length < 0) return false;
    bb->len = length;
    if (length == 0) {
        bb->ptr = nullptr;
        *outBuffer = nullptr;
        return true;
    }
    bb->ptr = static_cast<int8_t*>(malloc(static_cast<size_t>(length)));
    if (!bb->ptr) return false;
    *outBuffer = bb->ptr;
    return true;
}

static void* on_create_noop(void* args) { return args; }
static void on_destroy_noop(void*) {}

static binder_status_t on_transact_vibrator(
    AIBinder*, transaction_code_t code, const AParcel* in, AParcel* out) {
    switch (code) {
        case 1: { // getCapabilities() -> int32
            binder_status_t rc = write_ok(out);
            if (rc == 0) rc = AParcel_writeInt32(out, CAP_AMPLITUDE_CONTROL);
            return rc;
        }
        case 2: { // off()
            hidl_off();
            return write_ok(out);
        }
        case 3: { // on(int32 timeoutMs, IVibratorCallback cb)
            int32_t ms = 0;
            AParcel_readInt32(in, &ms);
            if (ms > 0) {
                hidl_on(static_cast<uint32_t>(ms));
            }
            return write_ok(out);
        }
        case 4: { // perform(Effect, EffectStrength, cb) -> int32 durationMs
            int32_t effect = 0;
            int8_t strength = 1;
            AParcel_readInt32(in, &effect);
            AParcel_readByte(in, &strength);
            int32_t dur = effect_to_duration_ms(effect);
            uint8_t amp = (strength == 0) ? 100 : (strength == 2 ? 255 : 180);
            hidl_set_amplitude(amp);
            hidl_on(static_cast<uint32_t>(dur));
            binder_status_t rc = write_ok(out);
            if (rc == 0) rc = AParcel_writeInt32(out, dur);
            return rc;
        }
        case 5:  // getSupportedEffects
        case 10: // getSupportedPrimitives
        case 13: // getSupportedAlwaysOnEffects
        case 23: // getSupportedBraking
            return write_empty_i32_array(out);
        case 6: { // setAmplitude(float)
            float amp = 0.0f;
            AParcel_readFloat(in, &amp);
            hidl_set_amplitude(float_amp_to_u8(amp));
            return write_ok(out);
        }
        case TX_GET_INTERFACE_VERSION: {
            binder_status_t rc = write_ok(out);
            if (rc == 0) rc = AParcel_writeInt32(out, AIDL_VIB_VERSION);
            return rc;
        }
        case TX_GET_INTERFACE_HASH: {
            binder_status_t rc = write_ok(out);
            if (rc == 0) rc = AParcel_writeString(out, AIDL_VIB_HASH, static_cast<int32_t>(strlen(AIDL_VIB_HASH)));
            return rc;
        }
        default:
            return write_unsupported(out);
    }
}

static binder_status_t on_transact_lge_vibrator(
    AIBinder*, transaction_code_t code, const AParcel* in, AParcel* out) {
    switch (code) {
        case 1: { // off()
            hidl_off();
            return write_ok(out);
        }
        case 2: { // on(int32 timeoutMs, cb)
            int32_t ms = 0;
            AParcel_readInt32(in, &ms);
            if (ms > 0) {
                hidl_on(static_cast<uint32_t>(ms));
            }
            return write_ok(out);
        }
        case 3: { // perform(Effect, EffectStrength, cb) -> int32 durationMs
            int32_t effect = 0;
            int8_t strength = 1;
            AParcel_readInt32(in, &effect);
            AParcel_readByte(in, &strength);
            int32_t dur = effect_to_duration_ms(effect);
            uint8_t amp = (strength == 0) ? 100 : (strength == 2 ? 255 : 180);
            hidl_set_amplitude(amp);
            hidl_on(static_cast<uint32_t>(dur));
            binder_status_t rc = write_ok(out);
            if (rc == 0) rc = AParcel_writeInt32(out, dur);
            return rc;
        }
        case 4: { // setAmplitude(float)
            float amp = 0.0f;
            AParcel_readFloat(in, &amp);
            hidl_set_amplitude(float_amp_to_u8(amp));
            return write_ok(out);
        }
        case 5: { // playEffectWithStrength(byte[] ivt, int32 effect, int32 strength)
            ByteBuf bb = {};
            int32_t effect = 0;
            int32_t strength = 0;
            binder_status_t rc = AParcel_readByteArray(in, &bb, byte_array_alloc);
            AParcel_readInt32(in, &effect);
            AParcel_readInt32(in, &strength);
            if (rc == 0 && bb.ptr && bb.len > 0) {
                int32_t hrc = hidl_play_ivt(reinterpret_cast<const uint8_t*>(bb.ptr),
                                            static_cast<uint32_t>(bb.len), effect, strength);
                if (hrc != 0) {
                    __android_log_print(LOG_WARN, LOG_TAG, "hidl_play_ivt returned %d (len=%d eff=%d str=%d)",
                                        hrc, bb.len, effect, strength);
                }
            }
            if (bb.ptr) free(bb.ptr);
            return write_ok(out);
        }
        case 6: { // setParameters(String16)
            return write_ok(out);
        }
        case TX_GET_INTERFACE_VERSION: {
            binder_status_t rc = write_ok(out);
            if (rc == 0) rc = AParcel_writeInt32(out, AIDL_LGE_VERSION);
            return rc;
        }
        case TX_GET_INTERFACE_HASH: {
            binder_status_t rc = write_ok(out);
            if (rc == 0) rc = AParcel_writeString(out, AIDL_LGE_HASH, static_cast<int32_t>(strlen(AIDL_LGE_HASH)));
            return rc;
        }
        default:
            return write_unsupported(out);
    }
}

static int run_self_test() {
    printf("[self-test] connecting HIDL vibrator backends...\n");
    int32_t r_amp = hidl_set_amplitude(200);
    printf("[self-test] hidl_set_amplitude(200) -> %d\n", r_amp);
    int32_t r_on = hidl_on(250);
    printf("[self-test] hidl_on(250) -> %d\n", r_on);
    usleep(300000);
    int32_t r_off = hidl_off();
    printf("[self-test] hidl_off() -> %d\n", r_off);

    // Sample Virtual_Key IVT buffer captured from dumpsys vibrator_manager on G7
    static const uint8_t sample_ivt[] = {
        1, 0, 2, 0, 28, 0, 58, 0, 0, 0, 7, 0, 241, 224, 1, 226,
        0, 0, 255, 48, 0, 0, 1, 0, 0, 0, 0, 32, 0, 0, 0, 102,
        243, 130, 98, 0, 0, 0, 24, 0, 'V', 0, 'i', 0, 'r', 0, 't', 0,
        'u', 0, 'a', 0, 'l', 0, '_', 0, 'K', 0, 'e', 0, 'y', 0, 0, 0,
        'V', 0, 'i', 0, 'r', 0, 't', 0, 'u', 0, 'a', 0, 'l', 0, '_', 0,
        'K', 0, 'e', 0, 'y', 0, ' ', 0, '#', 0, '1', 0, 0, 0
    };
    int32_t r_ivt = hidl_play_ivt(sample_ivt, static_cast<uint32_t>(sizeof(sample_ivt)), 0, 93);
    printf("[self-test] hidl_play_ivt(len=%u, eff=0, str=93) -> %d\n",
           static_cast<unsigned>(sizeof(sample_ivt)), r_ivt);

    bool ok = (r_on == 0 && r_off == 0 && r_ivt == 0);
    printf("[self-test] %s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}

extern "C" int main(int argc, char** argv) {
    if (argc > 1 && strcmp(argv[1], "--self-test") == 0) {
        return run_self_test();
    }

    __android_log_print(LOG_INFO, LOG_TAG, "Starting LG G7 AIDL->HIDL vibrator bridge");
    ABinderProcess_setThreadPoolMaxThreadCount(2);

    AIBinder_Class* vib_cls = AIBinder_Class_define(
        AIDL_VIB_DESC, on_create_noop, on_destroy_noop, on_transact_vibrator);
    AIBinder_Class* lge_cls = AIBinder_Class_define(
        AIDL_LGE_DESC, on_create_noop, on_destroy_noop, on_transact_lge_vibrator);
    if (!vib_cls || !lge_cls) {
        __android_log_print(LOG_ERR, LOG_TAG, "AIBinder_Class_define failed");
        return 1;
    }

    AIBinder* main_binder = AIBinder_new(vib_cls, nullptr);
    AIBinder* ext_binder = AIBinder_new(lge_cls, nullptr);
    if (!main_binder || !ext_binder) {
        __android_log_print(LOG_ERR, LOG_TAG, "AIBinder_new failed");
        return 1;
    }

    AIBinder_markVintfStability(main_binder);
    binder_status_t ext_rc = AIBinder_setExtension(main_binder, ext_binder);
    if (ext_rc != 0) {
        __android_log_print(LOG_ERR, LOG_TAG, "AIBinder_setExtension failed: %d", ext_rc);
        return 1;
    }

    binder_status_t add_rc = AServiceManager_addService(main_binder, AIDL_VIB_INSTANCE);
    if (add_rc != 0) {
        __android_log_print(LOG_ERR, LOG_TAG, "AServiceManager_addService(%s) failed: %d",
                            AIDL_VIB_INSTANCE, add_rc);
        return 1;
    }

    __android_log_print(LOG_INFO, LOG_TAG, "Registered %s (with %s extension)",
                        AIDL_VIB_INSTANCE, AIDL_LGE_DESC);
    ABinderProcess_startThreadPool();
    ABinderProcess_joinThreadPool();

    AIBinder_decStrong(ext_binder);
    AIBinder_decStrong(main_binder);
    return 0;
}

static const uint64_t g_empty_ctors[2] = { static_cast<uint64_t>(-1), 0 };
static const void* g_structors[3] = { g_empty_ctors, g_empty_ctors, g_empty_ctors };

extern "C" __attribute__((naked, used, noreturn)) void _start() {
    __asm__ volatile(
        "mov x0, sp\n"
        "mov x1, xzr\n"
        "adr x2, main\n"
        "adrp x3, %c0\n"
        "add x3, x3, :lo12:%c0\n"
        "b __libc_init\n"
        :
        : "i"(&g_structors)
    );
}
