package com.dapple.dapple.receiver

import java.io.Closeable
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class FtpServerTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test fun authenticationEventsRequireSuccessfulLoginAndTrackDisconnect() {
        val events = LinkedBlockingQueue<String>()
        val server = FtpServer(tmp.newFolder(), 0, "camera", "secret", 0..0, object : FtpServer.Listener {
            override fun onAuthenticated(peer: String) { events.add("in:$peer") }
            override fun onClientDisconnected(peer: String) { events.add("out:$peer") }
        })
        server.start()
        try {
            Socket("127.0.0.1", server.boundPort).use { socket ->
                socket.soTimeout = 4000
                val input = socket.getInputStream().bufferedReader()
                assertTrue(input.readLine().startsWith("220"))
                socket.getOutputStream().write("USER camera\r\nPASS wrong\r\nQUIT\r\n".toByteArray())
                assertTrue(input.readLine().startsWith("331"))
                assertTrue(input.readLine().startsWith("530"))
                assertTrue(input.readLine().startsWith("221"))
            }
            assertNull(events.poll(100, TimeUnit.MILLISECONDS))
            Client(server.boundPort).use { client ->
                assertEquals("in:127.0.0.1", events.poll(4, TimeUnit.SECONDS))
                client.command("PASS secret", 230)
                assertNull(events.poll(100, TimeUnit.MILLISECONDS))
                client.command("USER camera", 331)
                assertEquals("out:127.0.0.1", events.poll(4, TimeUnit.SECONDS))
                client.command("PASS secret", 230)
                assertEquals("in:127.0.0.1", events.poll(4, TimeUnit.SECONDS))
            }
            assertEquals("out:127.0.0.1", events.poll(4, TimeUnit.SECONDS))
        } finally { server.stop() }
    }

    private class Client(port: Int, password: String = "secret") : Closeable {
        val control = Socket("127.0.0.1", port).apply { soTimeout = 4000 }
        private val input = control.getInputStream().bufferedReader()
        init {
            expect(220)
            command("USER camera", 331)
            command("PASS $password", 230)
        }
        fun send(s: String) {
            control.getOutputStream().write("$s\r\n".toByteArray())
            control.getOutputStream().flush()
        }
        fun expect(code: Int): String {
            val line = input.readLine()
            assertTrue("Expected $code, got $line", line?.startsWith("$code ") == true)
            return line!!
        }
        fun command(s: String, code: Int): String { send(s); return expect(code) }
        fun passivePort(): Int {
            val numbers = command("PASV", 227).substringAfter('(').substringBefore(')').split(',').map(String::toInt)
            return numbers[4] * 256 + numbers[5]
        }
        fun begin(name: String): Socket {
            val data = Socket("127.0.0.1", passivePort())
            command("STOR $name", 150)
            return data
        }
        override fun close() = control.close()
    }

    @Test fun concurrentRetriesDoNotSharePartialFilesOrFailAtCompletion() {
        val root = tmp.newFolder()
        val progress = CountDownLatch(2)
        val server = FtpServer(root, 0, "camera", "secret", 0..0, object : FtpServer.Listener {
            override fun onUploadProgress(name: String, bytes: Long) { progress.countDown() }
        })
        server.start()
        try {
            Client(server.boundPort).use { first -> Client(server.boundPort).use { second ->
                val a = ByteArray(600 * 1024) { 17 }
                val b = ByteArray(600 * 1024) { 93 }
                first.begin("DSC00001.ARW").use { dataA -> second.begin("DSC00001.ARW").use { dataB ->
                    dataA.getOutputStream().write(a)
                    dataA.getOutputStream().flush()
                    dataB.getOutputStream().write(b)
                    dataB.getOutputStream().flush()
                    assertTrue("Both transfers must reach the server", progress.await(4, TimeUnit.SECONDS))
                    dataA.shutdownOutput()
                    first.expect(226)
                    dataB.shutdownOutput()
                    second.expect(226)
                } }
                val saved = root.listFiles()!!.filter { !it.name.startsWith('.') }
                assertEquals(2, saved.size)
                assertTrue(saved.any { it.readBytes().contentEquals(a) })
                assertTrue(saved.any { it.readBytes().contentEquals(b) })
                assertFalse(root.listFiles()!!.any { it.name.endsWith(".part") })
            } }
        } finally { server.stop() }
    }

    @Test fun disconnectedControlConnectionReleasesItsPassivePort() {
        val port = ServerSocket(0).use { it.localPort }
        val disconnected = CountDownLatch(1)
        val server = FtpServer(tmp.newFolder(), 0, "camera", "secret", port..port, object : FtpServer.Listener {
            override fun onClients(count: Int) { if (count == 0) disconnected.countDown() }
        })
        server.start()
        try {
            Client(server.boundPort).use { assertEquals(port, it.passivePort()) }
            assertTrue(disconnected.await(4, TimeUnit.SECONDS))
            Client(server.boundPort).use { assertEquals(port, it.passivePort()) }
        } finally { server.stop() }
    }

    @Test fun duplicateCompletionReportsTheRequestedNameAndNeverLogsThePassword() {
        val root = tmp.newFolder()
        val original = java.io.File(root, "DSC00001.JPG").apply { writeBytes(byteArrayOf(42)) }
        val done = LinkedBlockingQueue<Pair<String, String>>()
        val logs = CopyOnWriteArrayList<String>()
        val server = FtpServer(root, 0, "camera", "secret", 0..0, object : FtpServer.Listener {
            override fun onUploadDone(file: java.io.File, requestedName: String) { done.add(requestedName to file.name) }
            override fun onLog(line: String) { logs.add(line) }
        })
        server.start()
        try {
            Client(server.boundPort).use { client ->
                client.begin("DSC00001.JPG").use { it.getOutputStream().write(byteArrayOf(1, 2, 3)); it.shutdownOutput(); client.expect(226) }
                assertEquals("DSC00001.JPG" to "DSC00001_1.JPG", done.poll(4, TimeUnit.SECONDS))
                assertArrayEquals(byteArrayOf(42), original.readBytes())
                assertArrayEquals(byteArrayOf(1, 2, 3), java.io.File(root, "DSC00001_1.JPG").readBytes())
                assertTrue(logs.any { it.contains("226 Transfer complete") })
                assertFalse(logs.any { it.contains("secret") })
            }
        } finally { server.stop() }
    }

    @Test fun userChosenPasswordsAreComparedLiterallyWithoutComplexityRules() {
        for (password in listOf("1", " a b ", "密码 123", "")) {
            val server = FtpServer(tmp.newFolder(), 0, "camera", password, 0..0, object : FtpServer.Listener {})
            server.start()
            try { Client(server.boundPort, password).use { it.command("NOOP", 200) } } finally { server.stop() }
        }
    }
}
