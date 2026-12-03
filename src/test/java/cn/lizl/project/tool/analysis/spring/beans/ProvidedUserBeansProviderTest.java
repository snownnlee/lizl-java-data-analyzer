package cn.lizl.project.tool.analysis.spring.beans;

import cn.lizl.project.tool.analysis.http.BoundedSimpleAnalysisProvider;
import cn.lizl.project.tool.analysis.http.HttpAnalysisServer;
import cn.lizl.project.tool.analysis.spring.server.ServerAutoConfiguration;
import cn.lizl.project.tool.analysis.support.TestSupport;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.context.annotation.AnnotationConfigApplicationContext;
import org.springframework.core.env.MapPropertySource;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * 手工登记容器（{@code ProvidedUserBeans}）的装配契约：注入即用、名字固定、容量封顶。
 */
class ProvidedUserBeansProviderTest {

    @BeforeEach
    void setUp() {
        TestSupport.resetGlobalConfig();
    }

    @Test
    @DisplayName("beans 通道开启时提供手工登记容器，注册名固定为 ProvidedUserBeans")
    void shouldProvideProviderWhenBeansEnabled() {
        AnnotationConfigApplicationContext context = newBeansContext(true);
        try {
            BoundedSimpleAnalysisProvider provider = context.getBean(BoundedSimpleAnalysisProvider.class);

            assertEquals("ProvidedUserBeans", provider.getName(), "容器名即是 ?container= 的取值");
            assertEquals("providedUserBeansProvider", context.getBeanNamesForType(
                    BoundedSimpleAnalysisProvider.class)[0], "Bean 名应与方法名一致，便于按名字注入");
        } finally {
            context.close();
        }
    }

    @Test
    @DisplayName("注入后可直接 add 对象；超出 2000 上限时按登记先后淘汰最早的")
    void shouldEvictEarliestWhenExceedingCapacity() {
        AnnotationConfigApplicationContext context = newBeansContext(true);
        try {
            BoundedSimpleAnalysisProvider provider = context.getBean(BoundedSimpleAnalysisProvider.class);
            // 容量常量是 private，这里用字面量：同时把 README 里写明的 2000 锁住，改常量而忘改文档会变红
            int capacity = 2000;
            for (int i = 0; i <= capacity; i++) {
                provider.add("n" + i, new Object());
            }

            List<String> names = provider.getBeanNames(false);
            assertEquals(capacity, names.size(), "登记表必须收敛到容量上限");
            assertFalse(names.contains("n0"), "最早登记的对象应被淘汰，实际首项：" + names.get(0));
            assertEquals("n1", names.get(0), "淘汰的是最前面那个，其余顺序不变");
            assertEquals("n" + capacity, names.get(names.size() - 1), "最新登记的在末尾");
        } finally {
            context.close();
        }
    }

    @Test
    @DisplayName("beans 通道关闭时不装配手工登记容器")
    void shouldNotProvideProviderWhenBeansDisabled() {
        AnnotationConfigApplicationContext context = newBeansContext(false);
        try {
            assertEquals(0, context.getBeanNamesForType(BoundedSimpleAnalysisProvider.class).length,
                    "通道未开启时不应留下没人用的 provider");
        } finally {
            context.close();
        }
    }

    @Test
    @DisplayName("注入后登记的对象可在 ?container=ProvidedUserBeans 下访问到")
    void shouldServeRegisteredObjectUnderProvidedUserBeans(@TempDir Path tempDir) throws IOException {
        Map<String, Object> properties = new HashMap<>();
        properties.put("cn.lizl.java-data-analyzer.beans.enable", "true");
        properties.put("cn.lizl.java-data-analyzer.beans.lazy", "true");
        properties.put("cn.lizl.java-data-analyzer.beans.output-root-dir", tempDir.toString());
        properties.put("cn.lizl.java-data-analyzer.server.enable", "true");
        properties.put("cn.lizl.java-data-analyzer.server.port", "0");

        AnnotationConfigApplicationContext context = new AnnotationConfigApplicationContext();
        context.getEnvironment().getPropertySources().addFirst(new MapPropertySource("test", properties));
        context.register(BeansAutoConfiguration.class, ServerAutoConfiguration.class);
        context.refresh();
        try {
            // 模拟应用侧使用：注入容器，直接登记一个对象
            context.getBean(BoundedSimpleAnalysisProvider.class).add("orderDto", new SampleDto());

            HttpAnalysisServer server = context.getBean(HttpAnalysisServer.class);
            String base = "http://127.0.0.1:" + server.getBoundPort() + HttpAnalysisServer.DEFAULT_PATH_PREFIX;

            String containers = get(base + "/beans");
            assertTrue(containers.contains("ProvidedUserBeans"), "容器列表应含手工登记容器：" + containers);

            String page = get(base + "/bean/orderDto?container=ProvidedUserBeans");
            assertTrue(page.contains("sample-value-42"),
                    "页面应展示登记对象的值，实际前 200 字：" + page.substring(0, Math.min(200, page.length())));
        } finally {
            context.close();
        }
    }

    private static String get(String url) throws IOException {
        HttpURLConnection connection = (HttpURLConnection) new URL(url).openConnection();
        try {
            connection.setConnectTimeout(3000);
            connection.setReadTimeout(5000);
            InputStream stream = connection.getResponseCode() >= 400
                    ? connection.getErrorStream() : connection.getInputStream();
            ByteArrayOutputStream buffer = new ByteArrayOutputStream();
            if (stream != null) {
                byte[] chunk = new byte[4096];
                int read;
                while ((read = stream.read(chunk)) != -1) {
                    buffer.write(chunk, 0, read);
                }
                stream.close();
            }
            return new String(buffer.toByteArray(), StandardCharsets.UTF_8);
        } finally {
            connection.disconnect();
        }
    }

    @SuppressWarnings("unused")
    static class SampleDto {

        private String value = "sample-value-42";
    }

    private AnnotationConfigApplicationContext newBeansContext(boolean beansEnabled) {
        Map<String, Object> properties = new HashMap<>();
        properties.put("cn.lizl.java-data-analyzer.beans.enable", String.valueOf(beansEnabled));
        properties.put("cn.lizl.java-data-analyzer.beans.lazy", "true");

        AnnotationConfigApplicationContext context = new AnnotationConfigApplicationContext();
        context.getEnvironment().getPropertySources().addFirst(new MapPropertySource("test", properties));
        context.register(BeansAutoConfiguration.class);
        context.refresh();
        return context;
    }
}
