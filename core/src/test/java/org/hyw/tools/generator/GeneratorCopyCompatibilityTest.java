package org.hyw.tools.generator;

import static org.junit.Assert.assertEquals;

import java.util.HashMap;

import org.hyw.tools.generator.conf.GlobalConf;
import org.hyw.tools.generator.conf.dao.DataSourceConf;
import org.hyw.tools.generator.enums.Component;
import org.junit.Test;

/** 生成任务副本必须保留用户显式选择的兼容档位。 */
public class GeneratorCopyCompatibilityTest {

	@Test
	public void copyKeepsExplicitJava21Boot4Profile() {
		Generator generator = new Generator();
		GlobalConf global = new GlobalConf();
		global.setJavaVersion("21");
		global.setPlatformId("java21-boot4");
		generator.setGlobal(global);
		generator.setDataSource(new DataSourceConf());
		generator.setComponents(new HashMap<>());
		generator.applyCompatibility();

		Generator copied = generator.copy();

		assertEquals("java21-boot4", copied.getGlobal().getPlatformId());
		assertEquals("21", copied.getGlobal().getJavaVersion());
		assertEquals("4.0.7",
				copied.getComponents().get(Component.SPRINGBOOT).get("springboot_version"));
		assertEquals("4.0.0",
				copied.getComponents().get(Component.MYBATIS).get("mybatis_spring_boot_version"));
		assertEquals("3.5.16",
				copied.getComponents().get(Component.MYBATIS).get("mybatis_plus_version"));
		assertEquals("mybatis-plus-jsqlparser",
				copied.getComponents().get(Component.MYBATIS).get("mybatis_plus_jsqlparser_artifact"));
	}
}
