package org.hyw.tools.generator.web.controller;

import static org.junit.Assert.assertEquals;

import java.lang.reflect.Method;
import java.util.HashMap;
import java.util.Map;

import org.hyw.tools.generator.Generator;
import org.hyw.tools.generator.compat.CompatibilityMatrix;
import org.hyw.tools.generator.compat.CompatibilityProfile;
import org.hyw.tools.generator.conf.GlobalConf;
import org.hyw.tools.generator.enums.Component;
import org.junit.Test;

/**
 * 代码生成配置接口回归测试。
 */
public class CodeGenControllerTest {

	/** Java 21 + Spring Boot 4 默认版本首次提交时不应因覆盖配置未初始化而失败。 */
	@Test
	public void defaultVersionDoesNotRequireVersionOverrides() throws Exception {
		CodeGenController controller = new CodeGenController();
		Generator generator = new Generator();
		CompatibilityProfile profile = new CompatibilityProfile();
		Map<String, Object> springBootVersions = new HashMap<>();
		springBootVersions.put("springboot_version", "4.0.7");
		profile.getVersions().put(Component.SPRINGBOOT, springBootVersions);
		Method checkAndOverride = CodeGenController.class.getDeclaredMethod("checkAndOverride",
				Generator.class, CompatibilityProfile.class, Component.class, String.class, String.class);
		checkAndOverride.setAccessible(true);

		checkAndOverride.invoke(controller, generator, profile, Component.SPRINGBOOT,
				"springboot_version", "4.0.7");
	}

	/** 切换到 Java 21 / Boot 4 时必须覆盖历史 Java 17 档位。 */
	@Test
	public void java21Boot4SelectionReplacesStalePlatformId() {
		CodeGenController controller = new CodeGenController();
		GlobalConf global = new GlobalConf();
		global.setJavaVersion("21");
		global.setPlatformId("java17-boot3");

		CompatibilityProfile profile = controller.resolveStep2Profile(
				CompatibilityMatrix.loadDefault(), global, "4.0.7");

		assertEquals("java21-boot4", profile.getId());
		assertEquals("java21-boot4", global.getPlatformId());
	}

	/** Java 21 / Boot 3 也必须使用 Java 21 默认档位，而不是历史 Java 17 档位。 */
	@Test
	public void java21Boot3SelectionReplacesStalePlatformId() {
		CodeGenController controller = new CodeGenController();
		GlobalConf global = new GlobalConf();
		global.setJavaVersion("21");
		global.setPlatformId("java17-boot3");

		CompatibilityProfile profile = controller.resolveStep2Profile(
				CompatibilityMatrix.loadDefault(), global, "3.2.12");

		assertEquals("java21-boot3", profile.getId());
		assertEquals("java21-boot3", global.getPlatformId());
	}
}
