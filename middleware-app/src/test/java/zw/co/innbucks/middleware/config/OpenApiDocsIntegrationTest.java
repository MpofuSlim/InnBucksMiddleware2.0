package zw.co.innbucks.middleware.config;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.net.URL;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.env.YamlPropertySourceLoader;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.core.env.PropertySource;
import org.springframework.core.io.UrlResource;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.setup.MockMvcBuilders;
import org.springframework.web.context.WebApplicationContext;
import zw.co.innbucks.middleware.support.PostgresTestContainer;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.security.test.web.servlet.setup.SecurityMockMvcConfigurers.springSecurity;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * The OpenAPI document the app developers read (Swagger UI in dev and UAT) is generated at all, and the SHIPPED
 * exclusion keeps the internal webhook out of it.
 *
 * <p>springdoc is the one dependency here that has to match the Spring Boot minor it runs on, and nothing else
 * exercised it: a Boot bump that broke document generation would have passed the whole build and shown up only as a
 * 500 on a UAT Swagger page.
 *
 * <p>The test profile's application.yaml REPLACES the main one on the test classpath, so the exclusion is read from
 * the shipped file and applied here; without that the test would only prove what the test file says.
 */
@SpringBootTest
@Import(PostgresTestContainer.class)
class OpenApiDocsIntegrationTest {

    @Autowired WebApplicationContext context;
    @Autowired ObjectMapper objectMapper;

    MockMvc mvc;

    @DynamicPropertySource
    static void shippedExclusion(DynamicPropertyRegistry registry) throws IOException {
        Object exclusion = shippedApplicationYaml().getProperty("springdoc.paths-to-exclude");
        assertThat(exclusion).as("the shipped application.yaml sets springdoc.paths-to-exclude").isNotNull();
        registry.add("springdoc.paths-to-exclude", exclusion::toString);
    }

    @BeforeEach
    void setUp() {
        mvc = MockMvcBuilders.webAppContextSetup(context).apply(springSecurity()).build();
    }

    @Test
    void theDocumentIsGeneratedWithoutSignInAndNamesTheCustomerSurface() throws Exception {
        JsonNode doc = document();

        assertThat(doc.path("openapi").asText()).startsWith("3.");
        JsonNode paths = doc.path("paths");
        assertThat(paths.has("/auth/login")).as("/auth/login documented").isTrue();
        assertThat(paths.has("/transactions/transfer")).as("/transactions/transfer documented").isTrue();
        assertThat(paths.has("/me/profile")).as("/me/profile documented").isTrue();
    }

    @Test
    void theInternalWebhookIsNeverDocumented() throws Exception {
        List<String> internal = new ArrayList<>();
        document().path("paths").fieldNames().forEachRemaining(path -> {
            if (path.startsWith("/internal")) {
                internal.add(path);
            }
        });

        assertThat(internal).as("its path carries the shared-secret token").isEmpty();
    }

    private static PropertySource<?> shippedApplicationYaml() throws IOException {
        List<URL> candidates = new ArrayList<>();
        for (URL url : Collections.list(OpenApiDocsIntegrationTest.class.getClassLoader().getResources("application.yaml"))) {
            if (!url.toString().contains("/test-classes/")) {
                candidates.add(url);
            }
        }
        assertThat(candidates).as("exactly one main application.yaml on the classpath").hasSize(1);
        List<PropertySource<?>> sources = new YamlPropertySourceLoader().load("shipped application.yaml",
                new UrlResource(candidates.get(0)));
        assertThat(sources).as("the shipped application.yaml is a single document").hasSize(1);
        return sources.get(0);
    }

    private JsonNode document() throws Exception {
        String body = mvc.perform(get("/v3/api-docs"))
                .andExpect(status().isOk())
                .andReturn().getResponse().getContentAsString();
        return objectMapper.readTree(body);
    }
}
