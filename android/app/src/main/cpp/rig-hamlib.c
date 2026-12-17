/*
Hamlib rig control for GPS UTC Clock + WWV Decoder's WWV time sync: receive only (frequency
and mode, plus reading whether the radio is transmitting so a sync can stop).
It never keys the transmitter.

Built as librig-hamlib.so, linked against Hamlib's libhamlib.so
(LGPL-2.1-or-later), built from https://github.com/doodlecomms/hamlib-android.
Loaded only when the user picks Hamlib CAT tuning.

Android apps cannot open /dev/ttyUSB*, so the Kotlin side owns the USB serial
adapter (RigUsbSerial.kt) and lends Hamlib a byte pipe through the
"android-usb:<deviceId>:<portIndex>" serial path of the patched Hamlib build
(rpt_usb_serial_register). All Hamlib calls come from one rig thread; Hamlib's
bridge threads call back into Kotlin here.

The USB bridge follows the same approach as Rattlegram Plus Plus (0BSD).
*/

#include <jni.h>
#include <android/log.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <hamlib/rig.h>
#include <hamlib/rpt_usb_serial.h>

#define SERIAL_CLASS "com/k1jsc/gps_utc_clock/RigUsbSerial"
#define LOG_TAG "GpsUtcClockRig"

static JavaVM *javaVM;
static jclass serialClass;
static jmethodID midIsReady, midOpen, midRead, midWrite, midSetRts, midSetDtr, midFlush, midClose;
static pthread_key_t detachKey;

static int logHamlib(enum rig_debug_level_e level, rig_ptr_t arg, const char *format, va_list args) {
	(void) arg;
	__android_log_vprint(level <= RIG_DEBUG_ERR ? ANDROID_LOG_ERROR : level <= RIG_DEBUG_WARN ? ANDROID_LOG_WARN : ANDROID_LOG_DEBUG, LOG_TAG, format, args);
	return 0;
}

static void detachThread(void *unused) {
	(void) unused;
	(*javaVM)->DetachCurrentThread(javaVM);
}

static JNIEnv *threadEnv(void) {
	JNIEnv *env = NULL;
	if ((*javaVM)->GetEnv(javaVM, (void **) &env, JNI_VERSION_1_6) == JNI_OK)
		return env;
	if ((*javaVM)->AttachCurrentThread(javaVM, &env, NULL) != JNI_OK)
		return NULL;
	pthread_setspecific(detachKey, env);
	return env;
}

static int callInt(jmethodID mid, ...) {
	JNIEnv *env = threadEnv();
	if (!env)
		return -1;
	va_list args;
	va_start(args, mid);
	jint result = (*env)->CallStaticIntMethodV(env, serialClass, mid, args);
	va_end(args);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		return -1;
	}
	return result;
}

static int opIsReady(void) { return callInt(midIsReady); }

static int opOpen(int deviceId, int portIndex, int baudRate, int dataBits, int stopBits, int parity) {
	return callInt(midOpen, deviceId, portIndex, baudRate, dataBits, stopBits, parity);
}

static int opRead(unsigned char *buffer, int length, int timeoutMs) {
	JNIEnv *env = threadEnv();
	if (!env || length <= 0)
		return length == 0 ? 0 : -1;
	jbyteArray array = (*env)->NewByteArray(env, length);
	if (!array)
		return -1;
	jint count = (*env)->CallStaticIntMethod(env, serialClass, midRead, array, length, timeoutMs);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		count = -1;
	}
	if (count > 0)
		(*env)->GetByteArrayRegion(env, array, 0, count, (jbyte *) buffer);
	(*env)->DeleteLocalRef(env, array);
	return count;
}

static int opWrite(const unsigned char *buffer, int length, int timeoutMs) {
	JNIEnv *env = threadEnv();
	if (!env || length <= 0)
		return length == 0 ? 0 : -1;
	jbyteArray array = (*env)->NewByteArray(env, length);
	if (!array)
		return -1;
	(*env)->SetByteArrayRegion(env, array, 0, length, (const jbyte *) buffer);
	jint count = (*env)->CallStaticIntMethod(env, serialClass, midWrite, array, length, timeoutMs);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		count = -1;
	}
	(*env)->DeleteLocalRef(env, array);
	return count;
}

static int opSetRts(int state) { return callInt(midSetRts, state); }
static int opSetDtr(int state) { return callInt(midSetDtr, state); }
static int opFlush(void) { return callInt(midFlush); }
static int opClose(void) { return callInt(midClose); }

static const rpt_usb_serial_ops_t serialOps = {
	opIsReady, opOpen, opRead, opWrite, opSetRts, opSetDtr, opFlush, opClose
};

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {
	(void) reserved;
	javaVM = vm;
	JNIEnv *env;
	if ((*vm)->GetEnv(vm, (void **) &env, JNI_VERSION_1_6) != JNI_OK)
		return JNI_ERR;
	jclass local = (*env)->FindClass(env, SERIAL_CLASS);
	if (!local)
		return JNI_ERR;
	serialClass = (*env)->NewGlobalRef(env, local);
	midIsReady = (*env)->GetStaticMethodID(env, serialClass, "isReady", "()I");
	midOpen = (*env)->GetStaticMethodID(env, serialClass, "open", "(IIIIII)I");
	midRead = (*env)->GetStaticMethodID(env, serialClass, "read", "([BII)I");
	midWrite = (*env)->GetStaticMethodID(env, serialClass, "write", "([BII)I");
	midSetRts = (*env)->GetStaticMethodID(env, serialClass, "setRts", "(I)I");
	midSetDtr = (*env)->GetStaticMethodID(env, serialClass, "setDtr", "(I)I");
	midFlush = (*env)->GetStaticMethodID(env, serialClass, "flush", "()I");
	midClose = (*env)->GetStaticMethodID(env, serialClass, "close", "()I");
	if (!midIsReady || !midOpen || !midRead || !midWrite || !midSetRts || !midSetDtr || !midFlush || !midClose)
		return JNI_ERR;
	pthread_key_create(&detachKey, detachThread);
	rig_set_debug_callback(logHamlib, NULL);
	rig_set_debug(RIG_DEBUG_WARN);
	if (rpt_usb_serial_register(&serialOps) != RIG_OK)
		return JNI_ERR;
	return JNI_VERSION_1_6;
}

#define FN(name) Java_com_k1jsc_gps_1utc_1clock_HamlibNative_##name

/* Modes the model can receive in somewhere between 2.5 and 25 MHz (the WWV bands). */
static rmode_t hfRxModes(const struct rig_caps *caps) {
	rmode_t modes = 0;
	const freq_range_t *lists[] = {caps->rx_range_list1, caps->rx_range_list2, caps->rx_range_list3,
			caps->rx_range_list4, caps->rx_range_list5};
	for (int l = 0; l < 5; ++l)
		for (int i = 0; i < HAMLIB_FRQRANGESIZ && !RIG_IS_FRNG_END(lists[l][i]); ++i)
			if (lists[l][i].startf <= 25e6 && lists[l][i].endf >= 2.5e6)
				modes |= lists[l][i].modes;
	return modes;
}

static int collectModel(const struct rig_caps *caps, rig_ptr_t data) {
	JNIEnv *env = threadEnv();
	jobject list = (jobject) data;
	char line[200];
	snprintf(line, sizeof(line), "%u\t%d\t%d\t%s\t%s", (unsigned) caps->rig_model, (int) caps->port_type,
			hfRxModes(caps) != 0, caps->mfg_name, caps->model_name);
	jstring item = (*env)->NewStringUTF(env, line);
	jclass listClass = (*env)->GetObjectClass(env, list);
	jmethodID add = (*env)->GetMethodID(env, listClass, "add", "(Ljava/lang/Object;)Z");
	(*env)->CallBooleanMethod(env, list, add, item);
	(*env)->DeleteLocalRef(env, item);
	(*env)->DeleteLocalRef(env, listClass);
	return 1;
}

/* Adds "model\tportType\thf\tmanufacturer\tname" for every rig Hamlib knows (hf: receives 2.5-25 MHz). */
JNIEXPORT void JNICALL FN(listModels)(JNIEnv *env, jclass cls, jobject list) {
	(void) env;
	(void) cls;
	rig_load_all_backends();
	rig_list_foreach(collectModel, (rig_ptr_t) list);
}

/*
 * One model: {rateMin, rateMax, dataBits, stopBits, parity, portType, canGetFreq, canSetFreq,
 * canGetPtt, canGetMode, canSetMode}, rx modes in out[0]; null if Hamlib doesn't know it.
 */
JNIEXPORT jintArray JNICALL FN(modelInfo)(JNIEnv *env, jclass cls, jint model, jlongArray rxModesOut) {
	(void) cls;
	rig_load_all_backends();
	const struct rig_caps *caps = rig_get_caps((rig_model_t) model);
	if (!caps)
		return NULL;
	jint info[11] = {
		caps->serial_rate_min, caps->serial_rate_max, caps->serial_data_bits, caps->serial_stop_bits,
		caps->serial_parity, caps->port_type,
		caps->get_freq != NULL, caps->set_freq != NULL, caps->get_ptt != NULL,
		caps->get_mode != NULL, caps->set_mode != NULL
	};
	jlong modes = (jlong) hfRxModes(caps);
	(*env)->SetLongArrayRegion(env, rxModesOut, 0, 1, &modes);
	jintArray result = (*env)->NewIntArray(env, 11);
	if (result)
		(*env)->SetIntArrayRegion(env, result, 0, 11, info);
	return result;
}

/*
 * Receive ranges of a model as {start, end, start, end, ...} in Hz (list 1 and
 * list 2 merged), or null if Hamlib doesn't know it.
 */
/* Hamlib log level (RIG_DEBUG_*); TRACE logs every CAT command and reply. */
JNIEXPORT void JNICALL FN(setDebug)(JNIEnv *env, jclass cls, jint level) {
	(void) env;
	(void) cls;
	rig_set_debug((enum rig_debug_level_e) level);
}

JNIEXPORT jdoubleArray JNICALL FN(rxRanges)(JNIEnv *env, jclass cls, jint model) {
	(void) cls;
	rig_load_all_backends();
	const struct rig_caps *caps = rig_get_caps((rig_model_t) model);
	if (!caps)
		return NULL;
	jdouble out[4 * HAMLIB_FRQRANGESIZ];
	int n = 0;
	const freq_range_t *lists[] = {caps->rx_range_list1, caps->rx_range_list2};
	for (int l = 0; l < 2; ++l)
		for (int i = 0; i < HAMLIB_FRQRANGESIZ && !RIG_IS_FRNG_END(lists[l][i]); ++i) {
			out[n++] = lists[l][i].startf;
			out[n++] = lists[l][i].endf;
		}
	jdoubleArray result = (*env)->NewDoubleArray(env, n);
	if (result && n > 0)
		(*env)->SetDoubleArrayRegion(env, result, 0, n, out);
	return result;
}

static int setConf(RIG *rig, const char *name, const char *value) {
	hamlib_token_t token = rig_token_lookup(rig, name);
	if (token == RIG_CONF_END)
		return -RIG_EINVAL;
	return rig_set_conf(rig, token, value);
}

/*
 * Opens the rig. For a serial model, path is "android-usb:<id>:<port>" and the serial settings
 * apply; for a model with no port (the dummy radio) they are skipped. Stores the handle in
 * handleOut[0] and returns RIG_OK, or returns a negative Hamlib error code.
 */
JNIEXPORT jint JNICALL FN(open)(JNIEnv *env, jclass cls, jint model, jstring path, jint baudRate,
		jint dataBits, jint stopBits, jstring parity, jlongArray handleOut) {
	(void) cls;
	RIG *rig = rig_init((rig_model_t) model);
	if (!rig)
		return -RIG_ENIMPL;
	const int serial = rig->caps->port_type == RIG_PORT_SERIAL;
	const char *pathChars = (*env)->GetStringUTFChars(env, path, NULL);
	const char *parityChars = (*env)->GetStringUTFChars(env, parity, NULL);
	char number[16];
	const char *step = "setup";
	int rc = RIG_OK;
	if (serial) {
		step = "rig_pathname";
		rc = setConf(rig, step, pathChars);
		if (rc == RIG_OK) {
			step = "serial_speed";
			snprintf(number, sizeof(number), "%d", baudRate);
			rc = setConf(rig, step, number);
		}
		if (rc == RIG_OK) {
			step = "data_bits";
			snprintf(number, sizeof(number), "%d", dataBits);
			rc = setConf(rig, step, number);
		}
		if (rc == RIG_OK) {
			step = "stop_bits";
			snprintf(number, sizeof(number), "%d", stopBits);
			rc = setConf(rig, step, number);
		}
		if (rc == RIG_OK) {
			step = "serial_parity";
			rc = setConf(rig, step, parityChars);
		}
		/* Never drive the control lines: on many interfaces RTS or DTR keys the transmitter */
		if (rc == RIG_OK) {
			step = "rts_state";
			rc = setConf(rig, step, "OFF");
		}
		if (rc == RIG_OK) {
			step = "dtr_state";
			rc = setConf(rig, step, "OFF");
		}
	}
	if (rc == RIG_OK) {
		step = "poll_interval";
		setConf(rig, step, "0"); /* no background polling; not every build has it */
	}
	(*env)->ReleaseStringUTFChars(env, path, pathChars);
	(*env)->ReleaseStringUTFChars(env, parity, parityChars);
	if (rc == RIG_OK) {
		step = "rig_open";
		rc = rig_open(rig);
	}
	if (rc != RIG_OK) {
		__android_log_print(ANDROID_LOG_ERROR, LOG_TAG, "open failed at %s: %d %s", step, rc, rigerror2(rc));
		rig_cleanup(rig);
		return rc < 0 ? rc : -rc;
	}
	jlong handle = (jlong) (intptr_t) rig;
	(*env)->SetLongArrayRegion(env, handleOut, 0, 1, &handle);
	return RIG_OK;
}

JNIEXPORT void JNICALL FN(close)(JNIEnv *env, jclass cls, jlong handle) {
	(void) env;
	(void) cls;
	RIG *rig = (RIG *) (intptr_t) handle;
	if (!rig)
		return;
	rig_close(rig);
	rig_cleanup(rig);
}

/* Frequency in Hz into out[0]; returns RIG_OK or a negative Hamlib error code. */
JNIEXPORT jint JNICALL FN(getFreq)(JNIEnv *env, jclass cls, jlong handle, jdoubleArray out) {
	(void) cls;
	freq_t freq = 0;
	int rc = rig_get_freq((RIG *) (intptr_t) handle, RIG_VFO_CURR, &freq);
	if (rc != RIG_OK)
		return rc < 0 ? rc : -rc;
	jdouble v = freq;
	(*env)->SetDoubleArrayRegion(env, out, 0, 1, &v);
	return RIG_OK;
}

JNIEXPORT jint JNICALL FN(setFreq)(JNIEnv *env, jclass cls, jlong handle, jdouble hz) {
	(void) env;
	(void) cls;
	int rc = rig_set_freq((RIG *) (intptr_t) handle, RIG_VFO_CURR, hz);
	return rc < 0 ? rc : -rc;
}

/* Mode and filter width into out[0..1]; returns RIG_OK or a negative Hamlib error code. */
JNIEXPORT jint JNICALL FN(getMode)(JNIEnv *env, jclass cls, jlong handle, jlongArray out) {
	(void) cls;
	rmode_t mode = RIG_MODE_NONE;
	pbwidth_t width = 0;
	int rc = rig_get_mode((RIG *) (intptr_t) handle, RIG_VFO_CURR, &mode, &width);
	if (rc != RIG_OK)
		return rc < 0 ? rc : -rc;
	jlong values[2] = {(jlong) mode, (jlong) width};
	(*env)->SetLongArrayRegion(env, out, 0, 2, values);
	return RIG_OK;
}

/* Sets the mode; a negative width keeps the radio's current filter. */
JNIEXPORT jint JNICALL FN(setMode)(JNIEnv *env, jclass cls, jlong handle, jlong mode, jlong width) {
	(void) env;
	(void) cls;
	int rc = rig_set_mode((RIG *) (intptr_t) handle, RIG_VFO_CURR, (rmode_t) mode,
			width < 0 ? RIG_PASSBAND_NOCHANGE : (pbwidth_t) width);
	return rc < 0 ? rc : -rc;
}

/* 1 if the radio reports it is transmitting, 0 if not, or a negative Hamlib error code. */
JNIEXPORT jint JNICALL FN(getPtt)(JNIEnv *env, jclass cls, jlong handle) {
	(void) env;
	(void) cls;
	ptt_t ptt = RIG_PTT_OFF;
	int rc = rig_get_ptt((RIG *) (intptr_t) handle, RIG_VFO_CURR, &ptt);
	if (rc != RIG_OK)
		return rc < 0 ? rc : -rc;
	return ptt != RIG_PTT_OFF;
}

JNIEXPORT jstring JNICALL FN(errorText)(JNIEnv *env, jclass cls, jint code) {
	(void) cls;
	const char *text = rigerror2(code < 0 ? code : -code);
	return (*env)->NewStringUTF(env, text ? text : "Unknown error");
}

JNIEXPORT jstring JNICALL FN(version)(JNIEnv *env, jclass cls) {
	(void) cls;
	return (*env)->NewStringUTF(env, hamlib_version2);
}
