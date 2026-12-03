package cn.lizl.project.tool.analysis.spring.beans;

import cn.lizl.project.tool.analysis.http.AnalysisProvider;
import cn.lizl.project.tool.analysis.http.BeansHttpServiceHandler;
import cn.lizl.project.tool.analysis.http.BoundedSimpleAnalysisProvider;
import cn.lizl.project.tool.analysis.http.HttpServiceHandler;
import cn.lizl.project.tool.analysis.spring.server.ServerDisabledCondition;
import cn.lizl.project.tool.analysis.spring.server.ServerEnabledCondition;
import cn.lizl.project.tool.analysis.spring.server.ServerProperties;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.SmartInitializingSingleton;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Conditional;
import org.springframework.context.annotation.Configuration;

import java.util.logging.Logger;

/**
 * beans 通道的自动配置：只装配 bean 采集与它自己的 HTTP 处理器，不碰 HTTP 服务本身、不碰拦截器。
 *
 * <p>开关键 {@code cn.lizl.java-data-analyzer.beans.enable}，默认关闭。判定走
 * {@link BeansEnabledCondition} 直接读 {@code Environment}，不用 {@code @ConditionalOnProperty}：
 * 后者一次给多个属性名时要求<b>全部</b>满足，做不到「{@code enable} / {@code enabled} 任一即可」。
 * 注意只认这两个精确键，不做松散绑定——写别的变体一律静默不生效。
 *
 * <p>Bean 分两组，各自跟着自己的开关走：只在 {@code server.enable=true} 时存在的
 * {@link HttpServiceHandler} 留在本类；只在 {@code beans.enable=true} 时存在的通道 Bean（两个 provider
 * 与启停提示）收在嵌套配置类 {@link ChannelBeans} 里，条件写在类上，新增同类 Bean 时不必重复注解。
 *
 * <p>本类同时向容器提供一个 {@link HttpServiceHandler}，由 {@code ServerAutoConfiguration} 统一收集挂载——
 * 服务器那边不认识"beans"这个概念。
 */
// 不用 @AutoConfiguration（Boot 2.7 才有）：本库仍支持 Boot 2.6 宿主，该注解不可解析会让整库装配静默失效。
// 它带来的等价语义用 proxyBeanMethods=false 补齐；排序能力由 spring.factories / imports 名单决定，不依赖该注解。
@EnableConfigurationProperties(BeansProperties.class)
@Configuration(proxyBeanMethods = false)
public class BeansAutoConfiguration {

    private static final Logger LOG = Logger.getLogger(BeansAutoConfiguration.class.getName());

    /**
     * beans 端点的处理器。
     *
     * <p>只看 {@link ServerEnabledCondition}：
     * <ul>
     *   <li><b>没有 HTTP 服务就不要这个 Bean</b>——处理器只被 {@code ServerAutoConfiguration} 消费，
     *       服务不装配时它只是一份没人读的模板缓存</li>
     *   <li>不看 {@code beans.enable}：服务在、通道没开时没有任何 provider，处理器照常注册，
     *       访问该组能拿到「beans 通道未启用」的明确提示，而不是干巴巴的 not found</li>
     * </ul>
     *
     * <p>容器注册名由各 provider 的 {@code getName()} 决定（本通道的实现固定返回 {@code SpringBeans}），
     * 容器间是并列关系：都挂上；页面恒先出容器选择页，哪怕只挂了一个容器。
     */
    @Bean
    @Conditional(ServerEnabledCondition.class)
    public HttpServiceHandler beansHttpServiceHandler(ObjectProvider<AnalysisProvider> analysisProvider) {
        return new BeansHttpServiceHandler(analysisProvider.orderedStream().toArray(AnalysisProvider[]::new));
    }

    /**
     * 只在 {@code beans.enable=true} 时才存在的 Bean：条件提到类上，新增同类 Bean 时不必重复注解。
     *
     * <p>用嵌套配置类而不是把条件提到外层：外层的处理器只依赖 {@code server.enable}，而
     * {@link #beansServerDisabledReporter()} 恰恰要在<b>服务关闭</b>时才存在——外层条件会把
     * 这两种相反的语义一起抹平。
     */
    @Configuration(proxyBeanMethods = false)
    @Conditional(BeansEnabledCondition.class)
    static class ChannelBeans {

        /** 手工登记容器的注册名：即 {@code ?container=} 的取值，与 {@code SpringBeans} 并列展示在选择页 */
        private static final String PROVIDED_USER_BEANS_NAME = "ProvidedUserBeans";

        /** 手工登记容器的容量上限：超出后按登记先后淘汰，只摘登记、不删已落盘产物 */
        private static final int PROVIDED_USER_BEANS_CAPACITY = 2000;

        /** 通道开关：登记 Spring 里的 Bean，是 beans 通道的本体 */
        @Bean
        public SpringBeansAnalysisProvider springBeansAnalysisProvider(BeansProperties properties) {
            // RunningConfigurer 有状态（攒待分析对象、clear 清空），刻意不注册成 Bean：
            // 只由 handler 独占并串行使用，避免被其他方注入后并发操作
            return new SpringBeansAnalysisProvider(properties::newRunningConfigurer, properties);
        }

        /**
         * 手工登记入口：应用注入本 Bean 后直接 {@code add(名字, 对象)}，再在
         * {@code ?container=ProvidedUserBeans} 下查看，无需自己建 provider、也无需实现那套登记表。
         *
         * <p>与 {@link #springBeansAnalysisProvider} 是同一个通道下的并列容器。
         * 容量固定为 {@value #PROVIDED_USER_BEANS_CAPACITY}，超出后按登记先后淘汰
         * 最早的对象（{@link BoundedSimpleAnalysisProvider} 的语义），因此适合「按请求登记、进程长期不重启」
         * 的场景；淘汰只摘登记，已落盘的产物留在磁盘上，长期运行应定期清理产物目录。
         *
         * <p>同样独占一份 RunningConfigurer：它有状态（攒待分析对象、{@code clear()} 清空），
         * 共享会被别的任务抹掉。
         */
        @Bean
        public BoundedSimpleAnalysisProvider providedUserBeansProvider(BeansProperties properties) {
            return new BoundedSimpleAnalysisProvider(PROVIDED_USER_BEANS_NAME, PROVIDED_USER_BEANS_CAPACITY,
                    properties.newRunningConfigurer());
        }

        /**
         * 「本通道开着、但 HTTP 服务没开」的启动提示：没有网页入口时，{@code lazy=true}（默认）意味着
         * 只登记不分析，磁盘上永远不会出现产物——这种静默行为最容易被误判成功能坏了。
         */
        @Bean
        @Conditional(ServerDisabledCondition.class)
        public SmartInitializingSingleton beansServerDisabledReporter() {
            return () -> LOG.warning("bean 采集通道已启用，但 HTTP 服务未开启（" + ServerProperties.PREFIX + ".enable=false）："
                    + "按当前默认配置（lazy=true）不会有任何产物：只在首次访问 /bean/{name} 时才分析，"
                    + "而网页入口正是唯一入口。需要落盘请配置 " + BeansProperties.PREFIX + ".lazy=false，"
                    + "或配置 " + ServerProperties.PREFIX + ".enable=true 打开网页入口");
        }
    }
}
