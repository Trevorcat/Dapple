package com.dapple.dapple

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.*
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.content.Context
import android.content.BroadcastReceiver
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.*
import java.util.UUID

/** Bluetooth GATT transport, pairing and the secret store for the Sony camera (channel 'dapple/sony'). State machines live in Dart. */
@SuppressLint("MissingPermission")
class SonyBlePlugin(private val activity: Activity, messenger: BinaryMessenger, private val secrets: SecretStore) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private val channel = MethodChannel(messenger, "dapple/sony")
    private val events = EventChannel(messenger, "dapple/sony_events")
    private val main = Handler(Looper.getMainLooper())
    private val adapter get() = activity.getSystemService(BluetoothManager::class.java)?.adapter
    private var sink: EventChannel.EventSink? = null
    private var gatt: BluetoothGatt? = null
    private var mtu = 23
    private var pending: MethodChannel.Result? = null
    private var operation = ""
    private var target: UUID? = null
    private var timeout: Runnable? = null
    private var scan: ScanCallback? = null
    private var permissionContinuation: (() -> Unit)? = null
    private var permissionResult: MethodChannel.Result? = null
    private var disposed = false
    private var bondReceiver: BroadcastReceiver? = null

    // Metadata only: never pass characteristic values, credentials, device IDs,
    // names, exception messages, or complete MethodCall arguments to this log.
    private fun bondState(connection: BluetoothGatt? = gatt): Int = try {
        connection?.device?.bondState ?: -1
    } catch (_: SecurityException) { -1 }

    private fun trace(stage: String, op: String = operation, uuid: UUID? = target,
                      status: Int? = null, connection: BluetoothGatt? = gatt) {
        Log.i("DappleSonyBle", "stage=$stage operation=${op.ifEmpty { "none" }} " +
            "uuid=${uuid ?: "none"} status=${status ?: "none"} bondState=${bondState(connection)} " +
            "mtu=$mtu activeConnection=${connection != null && connection === gatt} pending=${pending != null}")
    }

    init { channel.setMethodCallHandler(this); events.setStreamHandler(this) }
    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) { sink = eventSink }
    override fun onCancel(arguments: Any?) { sink = null }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed) { result.error("disposed", "Sony transport is closed", null); return }
        try {
            when (call.method) {
                "scan", "connect", "characteristics", "read", "write", "notify", "disconnect", "beginPairing" -> permissions(result) { ble(call, result) }
                "readSecret" -> result.success(secrets.read(required(call, "key")))
                "writeSecret" -> { secrets.write(required(call, "key"), required(call, "value")); result.success(null) }
                "deleteSecret" -> { secrets.delete(required(call, "key")); result.success(null) }
                else -> result.notImplemented()
            }
        } catch (e: SecurityException) { methodFailure(result, "permission", "Platform denied permission for ${call.method}") }
        catch (e: Exception) { methodFailure(result, "sony", "${call.method}: ${e.javaClass.simpleName}") }
    }

    private fun methodFailure(result: MethodChannel.Result, code: String, message: String) {
        when {
            pending === result -> { fail(code, message); closeGatt("operation failed") }
            permissionResult === result -> { permissionResult = null; permissionContinuation = null; result.error(code, message, null) }
            else -> result.error(code, message, null)
        }
    }

    private fun required(call: MethodCall, key: String): String = requireNotNull(call.argument<String>(key)) { "$key is required" }
    private fun permissions(result: MethodChannel.Result, action: () -> Unit) {
        val needed = if (Build.VERSION.SDK_INT >= 31) listOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        else listOf(Manifest.permission.ACCESS_FINE_LOCATION)
        val missing = needed.filter { activity.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) { action(); return }
        if (permissionResult != null) { result.error("busy", "Permission request already pending", null); return }
        permissionResult = result
        permissionContinuation = action
        activity.requestPermissions(missing.toTypedArray(), PERMISSION_REQUEST)
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val result = permissionResult
        val action = permissionContinuation
        permissionResult = null; permissionContinuation = null
        if (grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }) {
            try { action?.invoke() } catch (_: SecurityException) { if (result != null) methodFailure(result, "permission", "Platform denied Bluetooth or Wi-Fi permission") }
            catch (e: Exception) { if (result != null) methodFailure(result, "sony", e.javaClass.simpleName) }
        } else result?.error("permission", "Bluetooth or nearby Wi-Fi permission denied", null)
        return true
    }

    private fun begin(result: MethodChannel.Result, name: String, uuid: UUID? = null): Boolean {
        if (pending != null) { result.error("busy", "A Bluetooth operation is pending", null); return false }
        pending = result; operation = name; target = uuid
        trace("request")
        timeout = Runnable {
            fail("timeout", "$name timed out")
            closeGatt("timeout") // Late callbacks must never complete a newer operation.
        }.also { main.postDelayed(it, if (name == "connect") 45_000 else 30_000) }
        return true
    }
    private fun finish(value: Any? = null) {
        if (pending != null) trace("completed")
        timeout?.let(main::removeCallbacks); timeout = null
        val result = pending; pending = null; operation = ""; target = null
        result?.success(value)
    }
    private fun fail(code: String, message: String) {
        val context = "operation=${operation.ifEmpty { "none" }} uuid=${target ?: "none"} bondState=${bondState()}"
        if (pending != null) trace("failed")
        timeout?.let(main::removeCallbacks); timeout = null
        val result = pending; pending = null; operation = ""; target = null
        result?.error(code, "$message [$context]", null)
    }
    private fun ble(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "disconnect") { stopScan(); fail("cancelled", "Bluetooth disconnected"); closeGatt("requested"); result.success(null); return }
        val bt = adapter
        if (bt == null || !bt.isEnabled) { result.error("bluetooth", "Enable Bluetooth before connecting", null); return }
        if (call.method == "scan") { startScan(result); return }
        if (call.method == "connect") {
            if (!begin(result, "connect")) return
            closeGatt("replaced", cancel = false)
            mtu = 23
            gatt = bt.getRemoteDevice(required(call, "id")).connectGatt(activity, false, callback, BluetoothDevice.TRANSPORT_LE)
            trace(if (gatt == null) "connectRejected" else "connectDispatched")
            if (gatt == null) fail("connect", "Could not start GATT connection")
            return
        }
        val connection = gatt ?: run { result.error("disconnected", "Connect to a camera first", null); return }
        if (call.method == "beginPairing") {
            if (pending != null) { result.error("busy", "A Bluetooth operation is pending", null); return }
            result.success(beginPairing(connection)); return
        }
        if (call.method == "characteristics") {
            connection.services.flatMap { it.characteristics }.forEach { trace("characteristicAvailable", "enumerate", it.uuid) }
            result.success(connection.services.flatMap { it.characteristics }.map { it.uuid.toString() }); return
        }
        val uuid = UUID.fromString(required(call, "uuid"))
        val characteristic = connection.services.flatMap { it.characteristics }.firstOrNull { it.uuid == uuid }
            ?: run { result.error("unsupported", "Camera characteristic $uuid is unavailable", null); return }
        if (!begin(result, call.method, uuid)) return
        try {
            val started = when (call.method) {
                "read" -> {
                    require(characteristic.properties and BluetoothGattCharacteristic.PROPERTY_READ != 0) { "Characteristic is not readable" }
                    connection.readCharacteristic(characteristic)
                }
                "write" -> {
                    val value = requireNotNull(call.argument<ByteArray>("value"))
                    if (!SonyGattPolicy.acceptsWrite(mtu, value.size)) {
                        fail("mtu", "Value exceeds negotiated ATT write limit ${SonyGattPolicy.maxWriteLength(mtu)}"); return
                    }
                    require(characteristic.properties and BluetoothGattCharacteristic.PROPERTY_WRITE != 0) { "Characteristic does not support acknowledged writes" }
                    if (Build.VERSION.SDK_INT >= 33) connection.writeCharacteristic(characteristic, value, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == BluetoothStatusCodes.SUCCESS
                    else { characteristic.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT; characteristic.value = value; connection.writeCharacteristic(characteristic) }
                }
                "notify" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    val descriptor = requireNotNull(characteristic.getDescriptor(CCCD)) { "CCCD unavailable" }
                    require(connection.setCharacteristicNotification(characteristic, enabled)) { "Notification registration failed" }
                    val value = if (!enabled) BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
                        else if (characteristic.properties and BluetoothGattCharacteristic.PROPERTY_NOTIFY != 0) BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                        else if (characteristic.properties and BluetoothGattCharacteristic.PROPERTY_INDICATE != 0) BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
                        else throw IllegalArgumentException("Characteristic cannot notify")
                    if (Build.VERSION.SDK_INT >= 33) connection.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
                    else { descriptor.value = value; connection.writeDescriptor(descriptor) }
                }
                else -> { fail("unsupported", "Unknown BLE method"); return }
            }
            trace(if (started) "dispatched" else "rejected")
            if (!started) fail("gatt", "Platform rejected ${call.method}")
        } catch (_: SecurityException) { fail("permission", "Bluetooth permission denied") }
        catch (e: Exception) { fail("gatt", e.javaClass.simpleName) }
    }

    private fun startScan(result: MethodChannel.Result) {
        if (pending != null || scan != null) { result.error("busy", "A Bluetooth operation is pending", null); return }
        val scanner = adapter?.bluetoothLeScanner ?: run { result.error("bluetooth", "BLE scanner unavailable", null); return }
        if (!begin(result, "scan")) return
        val devices = linkedMapOf<String, Map<String, String>>()
        val cb = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, scanResult: ScanResult) { main.post {
                if (scan !== this) return@post
                val name = scanResult.scanRecord?.deviceName ?: scanResult.device.name ?: ""
                val services = scanResult.scanRecord?.serviceUuids?.map { it.uuid.toString() }.orEmpty()
                if (name.contains("ILCE", true) || name.contains("Sony", true) || services.any { it.startsWith("8000cc00") || it.startsWith("8000ee00") }) {
                    val id = scanResult.device.address
                    devices[id] = mapOf("id" to id, "name" to name.ifEmpty { "Sony camera" })
                }
            } }
            override fun onScanFailed(errorCode: Int) { main.post { if (scan === this) { stopScan(); fail("scan", "BLE scan failed ($errorCode)") } } }
        }
        scan = cb
        try { scanner.startScan(cb) } catch (e: Exception) { stopScan(); fail("scan", e.javaClass.simpleName); return }
        main.postDelayed({ if (scan === cb) { stopScan(); finish(devices.values.toList()) } }, 5000)
    }
    private fun stopScan() { val cb = scan; scan = null; try { if (cb != null) adapter?.bluetoothLeScanner?.stopScan(cb) } catch (_: Exception) {} }
    private fun closeGatt(reason: String, cancel: Boolean = true) {
        if (gatt != null) trace("closing", "disconnect")
        clearBondReceiver()
        if (cancel) fail("disconnected", reason)
        val old = gatt; gatt = null; mtu = 23
        try { old?.disconnect() } catch (_: Exception) {}
        try { old?.close() } catch (_: Exception) {}
        if (old != null) sink?.success(mapOf("type" to "disconnected", "reason" to reason))
    }
    private fun status(g: BluetoothGatt, expected: String, uuid: UUID?, code: Int, value: Any? = null) {
        val matches = g === gatt && operation == expected && target == uuid
        trace(if (matches) "callback" else "ignoredCallback", expected, uuid, code, g)
        if (!matches) return
        if (code == BluetoothGatt.GATT_SUCCESS && expected == "read" && uuid == CC40 && value is ByteArray && value.size >= 3) {
            // Structural diagnostics only. Never print a slot name or its bytes.
            String(value, 3, value.size - 3, Charsets.UTF_8).split('\n').forEachIndexed { index, line ->
                Log.i("DappleSonyBle", "stage=cc40Structure index=$index length=${line.length} " +
                    "isExactNul=${line == "\u0000"} isEmpty=${line.isEmpty()}")
            }
        }
        if (code == BluetoothGatt.GATT_SUCCESS) finish(value)
        else {
            val authenticationError = code == 5 || code == 15
            val message = "$expected failed (GATT $code)" +
                if (authenticationError) "; accept platform pairing if requested" else ""
            fail(if (authenticationError) "authentication" else "gatt", message)
        }
    }
    private val callback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) { main.post {
            trace("connectionState$newState", "connect", null, status, g)
            if (g !== gatt) return@post
            if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) { closeGatt("GATT $status disconnected"); return@post }
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                // Pairing is initiated separately after the shared EE03/EE04 steps.
                trace("requestMtu", "connect", null, connection = g)
                if (!g.requestMtu(158) && !g.discoverServices()) {
                    fail("gatt", "Service discovery could not start"); closeGatt("discovery failed")
                }
            }
        } }
        override fun onMtuChanged(g: BluetoothGatt, value: Int, status: Int) { main.post {
            trace("mtuCallback$value", "connect", null, status, g)
            if (g !== gatt || operation != "connect") return@post
            mtu = if (status == BluetoothGatt.GATT_SUCCESS) value.coerceAtLeast(23) else 23
            if (!g.discoverServices()) { fail("gatt", "Service discovery could not start"); closeGatt("discovery failed") }
        } }
        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) { main.post {
            status(g, "connect", null, status, mapOf("mtu" to mtu, "maxWriteLength" to SonyGattPolicy.maxWriteLength(mtu)))
        } }
        override fun onServiceChanged(g: BluetoothGatt) { main.post {
            trace("serviceChanged", "connect", null, connection = g)
        } }
        @Deprecated("Legacy Android callback")
        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) { val value = c.value?.clone() ?: byteArrayOf(); main.post { status(g, "read", c.uuid, status, value) } }
        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray, status: Int) { main.post { status(g, "read", c.uuid, status, value.clone()) } }
        override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) { main.post { status(g, "write", c.uuid, status) } }
        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) { main.post { status(g, "notify", d.characteristic.uuid, status) } }
        @Deprecated("Legacy Android callback")
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) { notification(g, c.uuid, c.value?.clone() ?: byteArrayOf()) }
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) { notification(g, c.uuid, value.clone()) }
    }
    private fun clearBondReceiver() {
        bondReceiver?.let { try { activity.unregisterReceiver(it) } catch (_: Exception) {} }
        bondReceiver = null
    }
    private fun beginPairing(g: BluetoothGatt): Boolean {
        val maker = Build.MANUFACTURER.lowercase(java.util.Locale.ROOT)
        val workaround = Build.VERSION.SDK_INT >= 37 || listOf("oppo", "oneplus", "realme").any { maker.contains(it) }
        trace(if (workaround) "workaroundRequired" else "workaroundNotRequired", "beginPairing", null, connection = g)
        if (!workaround || g.device.bondState == BluetoothDevice.BOND_BONDED) {
            trace("usePairingCommand", "beginPairing", null, connection = g)
            return false
        }
        clearBondReceiver()
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                @Suppress("DEPRECATION") val device = intent?.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)
                if (device?.address != g.device.address || g !== gatt) return
                trace("bondStateChanged${intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, -1)}", "beginPairing", null, connection = g)
                when (intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.BOND_NONE)) {
                    BluetoothDevice.BOND_BONDED -> clearBondReceiver()
                    BluetoothDevice.BOND_NONE -> { fail("authentication", "Platform pairing was rejected or cancelled"); closeGatt("pairing failed") }
                }
            }
        }
        bondReceiver = receiver
        val filter = IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED)
        if (Build.VERSION.SDK_INT >= 33) activity.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
        else activity.registerReceiver(receiver, filter)
        if (g.device.bondState == BluetoothDevice.BOND_NONE && !g.device.createBond()) {
            trace("createBondRejected", "beginPairing", null, connection = g)
            clearBondReceiver()
            throw IllegalStateException("Platform pairing could not start")
        }
        trace("bondStartedOrPending", "beginPairing", null, connection = g)
        main.postDelayed({ if (bondReceiver === receiver) closeGatt("Platform pairing timed out") }, 45_000)
        return true
    }
    private fun notification(g: BluetoothGatt, uuid: UUID, value: ByteArray) { main.post {
        trace(if (g === gatt) "notification" else "ignoredNotification", "notify", uuid, connection = g)
        if (g === gatt) sink?.success(mapOf("type" to "notification", "uuid" to uuid.toString(), "value" to value))
    } }

    fun dispose() {
        disposed = true; stopScan(); closeGatt("disposed")
        permissionResult?.error("cancelled", "Sony transport disposed", null); permissionResult = null; permissionContinuation = null
        main.removeCallbacksAndMessages(null); sink = null
        channel.setMethodCallHandler(null); events.setStreamHandler(null)
    }
    companion object {
        private const val PERMISSION_REQUEST = 7513
        private val CCCD = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
        private val CC40 = UUID.fromString("0000cc40-0000-1000-8000-00805f9b34fb")
    }
}
