package dev.murmur.app

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.murmur_ffi.FfiModelPack

class MainActivity : ComponentActivity() {
    private val micPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) {}

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val app = application as MurmurApp
        setContent {
            MurmurAndroidHome(
                app = app,
                onRequestMic = { micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO) },
                onOpenImeSettings = { startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) },
                onOpenOverlaySettings = {
                    startActivity(
                        Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")),
                    )
                },
                onOpenAccessibilitySettings = { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) },
            )
        }
    }
}

@Composable
private fun MurmurAndroidHome(
    app: MurmurApp,
    onRequestMic: () -> Unit,
    onOpenImeSettings: () -> Unit,
    onOpenOverlaySettings: () -> Unit,
    onOpenAccessibilitySettings: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var packs by remember { mutableStateOf(app.engine.listModels()) }
    var history by remember { mutableStateOf(runCatching { app.engine.listHistory(25u) }.getOrDefault(emptyList())) }
    var busyPack by remember { mutableStateOf<String?>(null) }
    var tab by remember { mutableIntStateOf(0) }

    val paperBg = Color(0xFFF6F5F1)
    val ink = Color(0xFF191816)
    val muted = Color(0xFF625F58)
    val accent = Color(0xFFC84630)

    Scaffold(
        containerColor = paperBg,
        bottomBar = {
            NavigationBar(containerColor = Color.White) {
                NavigationBarItem(selected = tab == 0, onClick = { tab = 0 }, icon = { Text("Setup") }, label = { Text("Setup") })
                NavigationBarItem(selected = tab == 1, onClick = { tab = 1 }, icon = { Text("75L") }, label = { Text("Languages") })
                NavigationBarItem(
                    selected = tab == 2,
                    onClick = {
                        tab = 2
                        history = runCatching { app.engine.listHistory(25u) }.getOrDefault(emptyList())
                    },
                    icon = { Text("Log") },
                    label = { Text("History") },
                )
            }
        },
    ) { inner ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(inner)
                .padding(horizontal = 20.dp, vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Text("Murmur", fontSize = 24.sp, fontWeight = FontWeight.Bold, color = ink)
            Text("100% offline dictation across 75 languages", fontSize = 13.sp, color = muted)

            when (tab) {
                0 -> {
                    SetupCard("1. Microphone Permission", "Required for on-device voice capture.", "Allow Mic", onRequestMic)
                    SetupCard(
                        "2. Voice Keyboard (Recommended)",
                        "Enable Murmur Voice Keyboard for instant inline streaming with zero Accessibility access.",
                        "Open Keyboards",
                        onOpenImeSettings,
                    )
                    SetupCard(
                        "3. Floating Bubble Overlay (Optional)",
                        "Use Murmur alongside Gboard or Samsung Keyboard over any app.",
                        "Display Over Apps",
                        onOpenOverlaySettings,
                    )
                    SetupCard(
                        "4. Floating Bubble Paste Service (Optional)",
                        "Lets the Floating Bubble paste into focused text boxes (skips passwords & UPI/banking apps).",
                        "Accessibility",
                        onOpenAccessibilitySettings,
                    )
                }

                1 -> {
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        items(packs, key = { it.id }) { pack: FfiModelPack ->
                            Surface(
                                shape = RoundedCornerShape(12.dp),
                                color = Color.White,
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Row(
                                    modifier = Modifier.padding(14.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                ) {
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(pack.name, fontWeight = FontWeight.SemiBold, color = ink)
                                        Text(
                                            "${pack.languages.joinToString(", ")} · ${pack.gzBytes.toLong() / (1024L * 1024L)} MB",
                                            fontSize = 12.sp,
                                            color = muted,
                                        )
                                    }
                                    if (pack.status == "installed") {
                                        TextButton(onClick = {
                                            scope.launch {
                                                withContext(Dispatchers.IO) { app.engine.deleteModel(pack.id) }
                                                packs = app.engine.listModels()
                                            }
                                        }) {
                                            Text("Remove", color = accent)
                                        }
                                    } else {
                                        Button(
                                            enabled = busyPack == null,
                                            colors = ButtonDefaults.buttonColors(containerColor = ink),
                                            onClick = {
                                                busyPack = pack.id
                                                scope.launch {
                                                    withContext(Dispatchers.IO) { app.engine.prepareModel(pack.id) }
                                                    packs = app.engine.listModels()
                                                    busyPack = null
                                                }
                                            },
                                        ) {
                                            Text(if (busyPack == pack.id) "Loading…" else "Download")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                2 -> {
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        items(history, key = { it.id }) { rec ->
                            Surface(
                                shape = RoundedCornerShape(12.dp),
                                color = Color.White,
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Column(modifier = Modifier.padding(14.dp)) {
                                    Text(rec.cleanText, color = ink)
                                    Spacer(Modifier.height(4.dp))
                                    Text("${rec.language} · ${rec.wordCount} words", fontSize = 11.sp, color = muted)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SetupCard(title: String, body: String, actionLabel: String, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = Color.White,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f).padding(end = 12.dp)) {
                Text(title, fontWeight = FontWeight.SemiBold, color = Color(0xFF191816))
                Text(body, fontSize = 12.sp, color = Color(0xFF625F58))
            }
            Button(
                onClick = onClick,
                colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF191816)),
            ) {
                Text(actionLabel)
            }
        }
    }
}
