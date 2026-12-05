package com.ds.auth;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.cloud.client.discovery.EnableDiscoveryClient;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.context.annotation.ComponentScan;
import org.springframework.core.env.Environment;

@SpringBootApplication
@EnableDiscoveryClient
@ComponentScan({"com.ds.auth", "com.ds.common", "com.ds.api"})
public class AuthApplication {

    private static final Logger log = LoggerFactory.getLogger(AuthApplication.class);

    public static void main(String[] args) {
        ConfigurableApplicationContext context = SpringApplication.run(AuthApplication.class, args);
        Environment env = context.getEnvironment();
        log.info("服务已启动 >>> {} | 端口: {} | 环境: {}  ٩(๑•̀ω•́๑)۶",
                env.getProperty("spring.application.name", "ds-auth"),
                env.getProperty("local.server.port", env.getProperty("server.port", "-")),
                String.join(",", env.getActiveProfiles()));
    }
}