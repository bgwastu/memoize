package net.wastu.memoize

import android.app.Application
import coil3.ImageLoader
import coil3.SingletonImageLoader
import coil3.PlatformContext
import coil3.network.okhttp.OkHttpNetworkFetcherFactory
import coil3.request.crossfade
import okio.Path.Companion.toOkioPath
import coil3.disk.DiskCache
import coil3.memory.MemoryCache
import net.wastu.memoize.sync.MemoizeConnectionService
import net.wastu.memoize.sync.MemosClient
import net.wastu.memoize.ui.AppGraph
import net.wastu.memoize.widget.WidgetRefresh
import okhttp3.OkHttpClient
import java.io.File

class MemoizeApplication : Application(), SingletonImageLoader.Factory {
    val graph: AppGraph by lazy {
        AppGraph(this).also { graph ->
            graph.refreshWidgets = { WidgetRefresh.refresh(this) }
            WidgetRefresh.install(graph)
        }
    }

    override fun newImageLoader(context: PlatformContext): ImageLoader {
        return ImageLoader.Builder(context)
            .components {
                add(OkHttpNetworkFetcherFactory(callFactory = {
                    OkHttpClient.Builder()
                        .addInterceptor { chain ->
                            val request = chain.request()
                            val connection = graph.connection as? MemoizeConnectionService
                            val token = connection?.authenticatedToken()
                            val server = connection?.currentServer()
                            val builder = request.newBuilder()
                            if (!token.isNullOrBlank() && server != null && MemosClient.sameOrigin(request.url.toUri(), server)) {
                                builder.header("Authorization", "Bearer $token")
                            }
                            chain.proceed(builder.build())
                        }
                        .build()
                }))
            }
            .memoryCache {
                MemoryCache.Builder()
                    .maxSizePercent(context, 0.25)
                    .build()
            }
            .diskCache {
                DiskCache.Builder()
                    .directory(File(cacheDir, "memoize_image_cache").toOkioPath())
                    .maxSizeBytes(128L * 1024 * 1024)
                    .build()
            }
            .crossfade(true)
            .build()
    }
}
