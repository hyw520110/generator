<dependencyManagement>
		<dependencies>
			<!-- spring boot -->
			<dependency>
				<groupId>org.springframework.boot</groupId>
				<artifactId>spring-boot-dependencies</artifactId>
				<version><#noparse>${spring-boot.version}</#noparse></version>
				<type>pom</type>
				<scope>import</scope>
			</dependency>
<#if springcloud_version?has_content>
	<#if springcloud_alibaba_version?has_content>
			<!-- spring cloud alibaba -->
			<dependency>
				<groupId>com.alibaba.cloud</groupId>
				<artifactId>spring-cloud-alibaba-dependencies</artifactId>
				<version><#noparse>${spring-cloud-alibaba.version}</#noparse></version>
				<type>pom</type>
				<scope>import</scope>
			</dependency>
	</#if>
			<dependency>
				<groupId>org.springframework.cloud</groupId>
				<artifactId>spring-cloud-dependencies</artifactId>
				<version><#noparse>${spring-cloud.version}</#noparse></version>
				<type>pom</type>
				<scope>import</scope>
			</dependency>
</#if>
<#if ZOOKEEPER?? && ZOOKEEPER>
			<!-- spring cloud zookeeper -->
			<dependency>
				<groupId>org.springframework.cloud</groupId>
				<artifactId>spring-cloud-starter-zookeeper-config</artifactId>
				<version><#noparse>${spring-cloud-zookeeper.version}</#noparse></version>
			</dependency>
			<dependency>
				<groupId>org.springframework.cloud</groupId>
				<artifactId>spring-cloud-starter-zookeeper-discovery</artifactId>
				<version><#noparse>${spring-cloud-zookeeper.version}</#noparse></version>
			</dependency>
			<!-- apache curator -->
			<dependency>
				<groupId>org.apache.curator</groupId>
				<artifactId>curator-framework</artifactId>
				<version><#noparse>${curator.version}</#noparse></version>
			</dependency>
</#if>
<#if DUBBO?? && DUBBO>
			<!-- dubbo -->
			<dependency>
				<groupId>org.apache.dubbo</groupId>
				<artifactId>dubbo-bom</artifactId>
				<version><#noparse>${dubbo.version}</#noparse></version>
				<type>pom</type>
				<scope>import</scope>
			</dependency>
</#if>
<#if ZOOKEEPER?? && ZOOKEEPER>
			<!-- sentinel datasource zookeeper -->
			<dependency>
				<groupId>com.alibaba.csp</groupId>
				<artifactId>sentinel-datasource-zookeeper</artifactId>
				<version><#noparse>${sentinel.version}</#noparse></version>
			</dependency>
</#if>
	<#if MYBATIS?? && MYBATIS>
			<!-- mybatis -->
			<dependency>
				<groupId>org.mybatis.spring.boot</groupId>
				<artifactId>mybatis-spring-boot-starter</artifactId>
				<version><#noparse>${mybatis-spring-boot.version}</#noparse></version>
			</dependency>
		<#if (sqlType!'xml') != "plus">
			<!-- 分页插件（MyBatis-Plus 使用自身分页能力） -->
			<dependency>
				<groupId>com.github.pagehelper</groupId>
				<artifactId>pagehelper-spring-boot-starter</artifactId>
				<version><#noparse>${pagehelper.version}</#noparse></version>
			</dependency>
		</#if>
			<!-- druid 数据库连接池 -->
			<dependency>
				<groupId>com.alibaba</groupId>
				<artifactId>${druid_starter_artifact!'druid-spring-boot-starter'}</artifactId>
				<version><#noparse>${druid.version}</#noparse></version>
			</dependency>
<#if dbType == "mysql">
			<!-- mysql -->
			<dependency>
				<groupId>com.mysql</groupId>
				<artifactId>mysql-connector-j</artifactId>
				<version><#noparse>${mysql-connector.version}</#noparse></version>
			</dependency>
<#elseif dbType == "postgresql">
			<!-- postgresql -->
			<dependency>
				<groupId>org.postgresql</groupId>
				<artifactId>postgresql</artifactId>
				<version><#noparse>${postgresql.version}</#noparse></version>
			</dependency>
<#elseif dbType == "oracle">
			<!-- oracle -->
			<dependency>
				<groupId>com.oracle.database.jdbc</groupId>
				<artifactId>ojdbc8</artifactId>
				<version><#noparse>${oracle.version}</#noparse></version>
			</dependency>
<#elseif dbType == "sqlserver">
			<!-- sqlserver -->
			<dependency>
				<groupId>com.microsoft.sqlserver</groupId>
				<artifactId>mssql-jdbc</artifactId>
				<version><#noparse>${mssql.version}</#noparse></version>
			</dependency>
</#if>
	</#if>
<#if SWAGGER2?? && SWAGGER2>
			<!-- Knife4j for Spring Boot 3 -->
				<dependency>
					<groupId>com.github.xiaoymin</groupId>
					<artifactId>${knife4j_starter_artifact!'knife4j-openapi3-jakarta-spring-boot-starter'}</artifactId>
					<version><#noparse>${knife4j.version}</#noparse></version>
				</dependency>
</#if>
	<#if SPRINGBOOT?? && SPRINGBOOT>
				<!-- 其他 -->
				<dependency>
					<groupId>com.lmax</groupId>
					<artifactId>disruptor</artifactId>
					<version><#noparse>${disruptor.version}</#noparse></version>
				</dependency>
</#if>
	<#if JWT?? && JWT>
				<dependency>
					<groupId>io.jsonwebtoken</groupId>
					<artifactId>jjwt-api</artifactId>
				<version><#noparse>${jwt.version}</#noparse></version>
			</dependency>
			<dependency>
				<groupId>io.jsonwebtoken</groupId>
				<artifactId>jjwt-impl</artifactId>
				<version><#noparse>${jwt.version}</#noparse></version>
			</dependency>
			<dependency>
				<groupId>io.jsonwebtoken</groupId>
					<artifactId>jjwt-jackson</artifactId>
					<version><#noparse>${jwt.version}</#noparse></version>
				</dependency>
</#if>
	<#if SHIRO?? && SHIRO>
				<dependency>
					<groupId>org.apache.shiro</groupId>
					<artifactId>shiro-spring</artifactId>
				<version><#noparse>${shiro.version}</#noparse></version>
				<#if shiroClassifier?has_content>
				<classifier>${shiroClassifier}</classifier>
				</#if>
			</dependency>
			<dependency>
				<groupId>org.apache.shiro</groupId>
				<artifactId>shiro-core</artifactId>
				<version><#noparse>${shiro.version}</#noparse></version>
				<#if shiroClassifier?has_content>
				<classifier>${shiroClassifier}</classifier>
				</#if>
			</dependency>
			<dependency>
				<groupId>org.apache.shiro</groupId>
				<artifactId>shiro-web</artifactId>
				<version><#noparse>${shiro.version}</#noparse></version>
				<#if shiroClassifier?has_content>
				<classifier>${shiroClassifier}</classifier>
					</#if>
				</dependency>
</#if>
	<#if SPRINGBOOT?? && SPRINGBOOT>
				<!-- lombok -->
				<dependency>
					<groupId>org.projectlombok</groupId>
					<artifactId>lombok</artifactId>
					<version><#noparse>${lombok.version}</#noparse></version>
				</dependency>
</#if>
	<#if MYBATIS?? && MYBATIS && (sqlType!'xml') == "plus">
			<!-- mybatis-plus -->
			<dependency>
				<groupId>com.baomidou</groupId>
				<artifactId>mybatis-plus-core</artifactId>
				<version><#noparse>${mybatis.plus.version}</#noparse></version>
			</dependency>
			<dependency>
				<groupId>com.baomidou</groupId>
				<artifactId>mybatis-plus-generator</artifactId>
				<version><#noparse>${mybatis.plus.version}</#noparse></version>
			</dependency>
			<dependency>
				<groupId>com.baomidou</groupId>
				<artifactId>mybatis-plus-extension</artifactId>
				<version><#noparse>${mybatis.plus.version}</#noparse></version>
			</dependency>
			<dependency>
				<groupId>com.baomidou</groupId>
				<artifactId>${mybatis_plus_starter_artifact!'mybatis-plus-spring-boot3-starter'}</artifactId>
				<version><#noparse>${mybatis.plus.version}</#noparse></version>
				</dependency>
	<#if mybatis_plus_jsqlparser_artifact?? && mybatis_plus_jsqlparser_artifact?has_content>
			<dependency>
				<groupId>com.baomidou</groupId>
				<artifactId>${mybatis_plus_jsqlparser_artifact}</artifactId>
				<version><#noparse>${mybatis.plus.version}</#noparse></version>
			</dependency>
	</#if>
	</#if>
			</dependencies>
	</dependencyManagement>
